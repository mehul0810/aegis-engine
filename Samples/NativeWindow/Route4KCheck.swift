import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import QuartzCore

/// Opt-in, serial 4K control for the same live scene used by the small diagnostic.
/// Timings include readback, exclude hashing, and never count as presentations.
@MainActor
final class Route4KCheck {
    private static let width = 3840, height = 2160
    private static let bytes = width * height * 4
    private static let limit = 160 << 20
    private let targets: SceneSnapshotRenderTargetSet
    private let resolved: RouteResolveOutput
    private let copy: any MTLBuffer
    private let staging: ResourceResidencyLease
    private let ledger: ResourceResidencyBudget
    private var hashes: [SHA256.Digest] = []
    private var cpu: [Double] = [], gpu: [Double] = [], wall: [Double] = []
    private var peakFootprint: UInt64 = 0
    private var peakMetal: UInt64 = 0
    private var thermalStates = Set<Int>()

    static func run() async throws {
        let ledger = try await pairedSessions()
        for _ in 0..<100 where ledger.snapshot.liveLeaseCount != 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let end = ledger.snapshot
        guard end.currentEstimatedByteCount == 0, end.liveLeaseCount == 0 else {
            throw RenderError.badCommand("4K control resources did not drain")
        }
        print("4K control outstanding leases", end.liveLeaseCount)
    }

    private static func pairedSessions() async throws -> ResourceResidencyBudget {
        let control = try Route4KCheck()
        try await ContinuityRoute.sessions(visible: false, fourK: control)
        try control.finish()
        return control.ledger
    }

    // Separate pool for this diagnostic. The live route keeps its 64 MiB limit.
    private init() throws {
        let limit = Self.limit
        guard let device = MTLCreateSystemDefaultDevice(), Self.bytes <= device.maxBufferLength,
              let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: limit,
                maximumStagingEstimatedBytes: limit, maximumResidentEstimatedBytes: limit,
                maximumInFlightRetirementEstimatedBytes: limit, maximumTotalEstimatedBytes: limit,
                maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 4),
              let charge = ResourceResidencyEstimate(logicalByteCount: Self.bytes, estimatedByteCount: Self.bytes)
        else { throw RenderError.resources }
        ledger = ResourceResidencyBudget(limits: limits)
        let pool = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: limit, sharedBudget: ledger)
        targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: Self.width, height: Self.height, residencyBudget: pool)
        resolved = try RouteResolveOutput(targets: targets, ledger: ledger, phase: .resident)
        staging = try ledger.admit(charge, to: .staging)
        guard let copy = device.makeBuffer(length: Self.bytes, options: .storageModeShared),
              copy.allocatedSize <= Self.bytes else { throw RenderError.resources }
        self.copy = copy
    }

    func check(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer, cycle: Int) throws {
        let tick = Int(snapshot.frameIdentifier)
        guard (0...1).contains(cycle), (1...32).contains(tick), cpu.count == cycle * 32 + tick - 1
        else { throw RenderError.badCommand("4K tick order") }
        let hash = try render(snapshot, renderer: renderer, scheduled: true)
        if cycle == 0 {
            guard hashes.last != hash else { throw RenderError.badCommand("Stale 4K output") }
            hashes.append(hash)
        } else {
            guard hashes[tick - 1] == hash else { throw RenderError.badCommand("4K replay mismatch") }
        }
        if [1, 8, 12, 16, 22, 25, 28, 32].contains(tick) {
            guard try render(snapshot, renderer: renderer, scheduled: false) == hash
            else { throw RenderError.badCommand("4K direct reference mismatch") }
        }
        let sample = MetalMemorySample(device: renderer.device)
        guard let footprint = sample.processPhysicalFootprintBytes else { throw RenderError.resources }
        peakFootprint = max(peakFootprint, UInt64(footprint))
        peakMetal = max(peakMetal, UInt64(sample.metalAllocatedBytes))
        thermalStates.insert(ProcessInfo.processInfo.thermalState.rawValue)
    }

    private func render(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                        scheduled: Bool) throws -> SHA256.Digest {
        // Serial completion permits poisoning the previous result. A skipped
        // direct readback must never inherit the scheduled sample's digest.
        if !scheduled {
            copy.contents().assumingMemoryBound(to: UInt8.self).pointee ^= 0xff
        }
        let start = CACurrentMediaTime()
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let pass = targets.makeRenderPassDescriptor()
        let stats = try scheduled
            ? renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                                       renderTargets: targets, pass: pass, frame: frame)
            : renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID, pass: pass, frame: frame)
        guard stats.submittedInstances == snapshot.instances.count else { throw RenderError.resources }
        if scheduled {
            try renderer.encodeResolve(renderTargets: targets, to: resolved.texture, frame: frame)
        }
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: scheduled ? resolved.texture : targets.colorTexture,
                      sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: .init(width: Self.width, height: Self.height, depth: 1),
                      to: copy, destinationOffset: 0, destinationBytesPerRow: Self.width * 4,
                      destinationBytesPerImage: Self.bytes)
        }
        try frame.submit()
        let submitted = CACurrentMediaTime()
        try frame.waitUntilCompleted()
        let end = CACurrentMediaTime()
        guard frame.status == .completed, frame.gpuEndTime > frame.gpuStartTime else { throw RenderError.resources }
        if scheduled {
            cpu.append((submitted - start) * 1000)
            gpu.append((frame.gpuEndTime - frame.gpuStartTime) * 1000)
            wall.append((end - start) * 1000)
        }
        var hash = SHA256()
        hash.update(bufferPointer: UnsafeRawBufferPointer(start: copy.contents(), count: Self.bytes))
        return hash.finalize()
    }

    private func finish() throws {
        let budget = 1000.0 / 60
        guard hashes.count == 32, cpu.count == 64, gpu.count == 64, wall.count == 64,
              let encode = FrameStatistics(milliseconds: cpu, budget: budget),
              let execution = FrameStatistics(milliseconds: gpu, budget: budget),
              let serial = FrameStatistics(milliseconds: wall, budget: budget)
        else { throw RenderError.badCommand("Incomplete 4K diagnostic") }
        print("Offscreen 3840x2160 scheduled 64 replay matches 32 direct matches 16 presented 0")
        print("4K serial incl readback p95 ms CPU submit", encode.p95Milliseconds, "GPU", execution.p95Milliseconds,
              "wall", serial.p95Milliseconds, "wall over 16.67 ms", serial.overBudget)
        print("4K peak sampled bytes footprint", peakFootprint, "Metal", peakMetal,
              "extra pool peak estimate", ledger.snapshot.peakEstimatedByteCount,
              "thermal raw states", thermalStates.sorted())
    }
}
