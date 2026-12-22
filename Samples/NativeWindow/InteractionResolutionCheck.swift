import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX

/// The small GPU budget forces transitions. Readback is part of each timed command.
@MainActor
func verifyInteractionResolution() throws {
    let failure = InteractionSimulation.Failure.verificationFailed
    let cap = 32 << 20
    guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
        maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: cap,
        maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
        maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 12) else { throw failure }
    let ledger = ResourceResidencyBudget(limits: limits)
    let renderer = try SceneSnapshotRenderer(color: .rgba16Float, meshes: SnapshotLabScene.makeMeshes(),
        budget: HomeScene.limits().rendererBudget, sharedBudget: ledger)
    let baseline = ledger.snapshot
    let supported = MTLFXSpatialScalerDescriptor.supportsDevice(renderer.device)
    let simulation = try InteractionSimulation()
    let size = SIMD2(640, 360)
    func destination(_ size: SIMD2<Int>) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
            width: size.x, height: size.y, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        guard let texture = renderer.device.makeTexture(descriptor: descriptor) else { throw failure }
        return texture
    }
    let output = try destination(size)
    let small = try destination(size / 2)
    guard let readback = renderer.device.makeBuffer(length: size.x * size.y * 4, options: .storageModeShared)
    else { throw failure }

    func exercise() throws {
        let view = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger, budgetMilliseconds: 0.000001)
        func encode(_ frame: SceneSnapshotFrame, _ target: any MTLTexture,
                    _ enabled: Bool = true, _ reset: Bool = false) throws -> AdaptiveSceneResolution.Decision {
            guard let scene = SnapshotLabScene.makeSnapshot(aspectRatio: 16.0 / 9,
                frameIdentifier: simulation.tickCount, elapsedSeconds: 0, interactivePose: simulation.pose)
            else { throw failure }
            return try view.encode(snapshot: scene, viewIdentifier: SnapshotLabScene.viewID,
                output: target, frame: frame, spatialEnabled: enabled, reset: reset)
        }
        @discardableResult
        func draw(_ width: Int, _ mode: AdaptiveSceneResolution.Mode, enabled: Bool = true,
                  reset: Bool = false, resized: Bool = false) throws -> Data {
            let target = resized ? small : output
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let result = try encode(frame, target, enabled, reset)
            guard result.input == SIMD2(width, width * 9 / 16),
                  result.output == SIMD2(target.width, target.height), result.mode == mode else {
                print("Unexpected resolution", result, "expected", width, mode)
                throw failure
            }
            let count = target.width * target.height * 4
            try frame.withBlitCommandEncoder { blit in
                blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                    sourceSize: .init(width: target.width, height: target.height, depth: 1),
                    to: readback, destinationOffset: 0, destinationBytesPerRow: target.width * 4,
                    destinationBytesPerImage: count)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed, frame.error == nil else { throw failure }
            let pixels = readback.contents().assumingMemoryBound(to: UInt32.self)
            guard (1..<(count / 4)).contains(where: { pixels[$0] != pixels[0] }) else { throw failure }
            return Data(bytes: pixels, count: count)
        }
        let native: AdaptiveSceneResolution.Mode = supported ? .native : .unavailable
        let reference = try draw(640, native)
        for _ in 1...3 { try draw(640, native) }
        let first = try draw(supported ? 480 : 640, supported ? .spatial : native)
        for _ in 1...3 { try draw(supported ? 480 : 640, supported ? .spatial : native) }
        let second = try draw(supported ? 320 : 640, supported ? .spatial : native)
        guard !supported || (first != reference && second != first),
              try draw(640, .unavailable, enabled: false) == reference else { throw failure }

        let pending = try renderer.beginFrame()
        _ = try encode(pending, output)
        do {
            _ = try encode(pending, output)
            throw failure
        } catch AdaptiveSceneResolution.Failure.busy {}
        pending.abandon()
        guard try draw(640, native) == reference else { throw failure }
        let remaining = cap - ledger.snapshot.currentEstimatedByteCount
        guard let estimate = ResourceResidencyEstimate(logicalByteCount: remaining, estimatedByteCount: remaining)
        else { throw failure }
        let pressure = try ledger.admit(estimate, to: .resident)
        do {
            try draw(320, native, resized: true)
            throw failure
        } catch is ResourceResidencyBudgetError {}
        for _ in 1...3 { try draw(640, native) }
        guard try draw(640, supported ? .denied : native) == reference,
              ledger.release(pressure) else { throw failure }
        try draw(640, supported ? .denied : native)
        try draw(320, native, resized: true)
        guard try draw(640, native) == reference else { throw failure }
        for tick in 1...5 {
            try simulation.stepWithRecovery(launch: tick == 1)
            let lowered = supported && tick >= 4
            try draw(lowered ? 480 : 640, lowered ? .spatial : native)
        }
        try draw(640, native, reset: true)
    }
    try exercise()
    let final = ledger.snapshot
    guard final.currentEstimatedByteCount == baseline.currentEstimatedByteCount,
          final.liveLeaseCount == baseline.liveLeaseCount else { throw failure }
    print("Adaptive interaction offscreen", renderer.device.name,
          supported ? "640x360 -> 480x270 -> 320x180 -> native, scaler denial recovered" : "native only",
          "resize and abandonment recovered, peak ledger bytes", final.peakEstimatedByteCount,
          "target leases after drain", final.liveLeaseCount - baseline.liveLeaseCount)
}
