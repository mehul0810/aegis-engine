import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import MetalFX
import AegisPlatform

/// Compare the same immutable boarding snapshots before and after a camera cut.
/// Submit readback separately so it cannot drive the resolution policy.
@MainActor
func verifyInteractionResolution4K(overlap: Bool = false, tier: AdaptiveResolution.Tier? = nil,
                                   pressure: Bool = false, pressureGate: Bool = false, pressureMonitor: Bool = false,
                                   pressureDevice: Bool = false) throws {
    let failure = InteractionSimulation.Failure.verificationFailed
    let cap = 512 << 20
    guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device),
          let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
              maximumStagingEstimatedBytes: cap, maximumResidentEstimatedBytes: cap,
              maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
              maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 16)
    else { throw RenderError.badCommand("4K comparison requires MetalFX spatial support") }
    let ledger = ResourceResidencyBudget(limits: limits)

    func compare() throws -> [SHA256.Digest] {
        var digests = [SHA256.Digest]()
        let route = try SnapshotInteractionLab.driveReplay(controller: false, doors: true)
        guard let cut = route.firstIndex(where: { $0.driving }), cut >= 12, cut + 12 <= route.count
        else { throw failure }
        let scene = try VehicleTripScene(doors: true)
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: scene.meshes,
            budget: HomeScene.limits().rendererBudget, sharedBudget: ledger)
        let size = SIMD2(3840, 2160), bytes = size.x * size.y * 4
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
            width: size.x, height: size.y, mipmapped: false)
        desc.storageMode = .private
        desc.usage = .renderTarget
        let estimate = max(bytes, device.heapTextureSizeAndAlign(descriptor: desc).size)
        guard let color = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: estimate),
              let readback = ResourceResidencyEstimate(logicalByteCount: bytes * 2, estimatedByteCount: bytes * 2)
        else { throw failure }
        let targetLease = try ledger.admit(color, to: .resident)
        let copyLease = try ledger.admit(readback, to: .staging)
        defer { withExtendedLifetime((targetLease, copyLease)) {} }
        guard let output = device.makeTexture(descriptor: desc), output.allocatedSize <= estimate,
              let buffers = device.makeBuffer(length: bytes * 2, options: .storageModeShared),
              buffers.allocatedSize <= bytes * 2 else { throw failure }
        if pressureGate || pressureMonitor || pressureDevice {
            guard let snapshot = scene.snapshot(route[cut], aspect: 16.0 / 9,
                frame: UInt64(cut + 1), cabin: true) else { throw failure }
            try verifyPressureGate(renderer: renderer, ledger: ledger, snapshot: snapshot, output: output,
                                   useMonitor: pressureMonitor, useDevicePressure: pressureDevice)
            return []
        }
        if pressure {
            guard let tier, let snapshot = scene.snapshot(route[cut], aspect: 16.0 / 9,
                frame: UInt64(cut + 1), cabin: true) else { throw failure }
            try verifyTierRecovery(tier, renderer: renderer, ledger: ledger, snapshot: snapshot,
                                   output: output, buffers: buffers)
            return []
        }
        let native = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger, budgetMilliseconds: 1000 / 60)
        let spatialSize = tier?.size ?? SIMD2(2880, 1620)
        let profile = tier.map { AdaptiveResolution.Profile.reconstructed4K(initial: $0) }
            ?? .automatic(minimumScale: .threeQuarters)
        let adaptive = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: tier == nil ? 0.000001 : 1000, maximumFramesInFlight: 1, profile: profile)
        var referenceTimes = [Double](), scaledTimes = [Double]()
        var worstMean = 0.0, worstFraction = 0.0
        var previous: SHA256.Digest?
        for offset in -12..<12 {
            try autoreleasepool {
                let index = cut + offset
                let reset = offset == -12 || offset == 0
                let scale = tier != nil || offset >= -8 && offset < 0 || offset >= 4
                guard let snapshot = scene.snapshot(route[index], aspect: 16.0 / 9, frame: UInt64(index + 1),
                                                    cabin: offset >= 0) else { throw failure }
                // Alternate the first draw without capturing Metal resources in
                // a local function across the autorelease pool boundary.
                var fixed = 0.0, measured = 0.0
                for pass in 0..<2 {
                    let reference = (pass == 0) == offset.isMultiple(of: 2)
                    let view = reference ? native : adaptive
                    let frame = try renderer.beginFrame()
                    defer { frame.abandon() }
                    let decision = try view.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                        output: output, frame: frame, spatialEnabled: !reference, reset: reset)
                    let reduced = !reference && scale
                    guard decision.output == size, decision.input == (reduced ? spatialSize : size),
                          decision.mode == (reference ? .unavailable : reduced ? .spatial : .native),
                          (decision.previousGPUTimeMS == nil) == reset
                    else { throw RenderError.badCommand("4K resolution mismatch at offset \(offset): \(decision)") }
                    let sampling = tier != nil && !reference && offset == -12
                    let pair = sampling ? view.sample(frame) : nil
                    if sampling && pair == nil { throw failure }
                    try frame.submit()
                    try frame.waitUntilCompleted()
                    guard frame.status == .completed, frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime
                    else { throw failure }
                    try readBoardingOutput(renderer, output, buffers, offset: reference ? 0 : bytes)
                    if let pair {
                        guard pair.internalImage.width == spatialSize.x, pair.internalImage.height == spatialSize.y,
                              pair.outputImage.width == size.x, pair.outputImage.height == size.y
                        else { throw failure }
                        let rowBytes = size.x * 4
                        var row = [UInt8](repeating: 0, count: rowBytes)
                        try row.withUnsafeMutableBytes { line in
                            guard let address = line.baseAddress else { throw failure }
                            for y in 0..<size.y {
                                pair.outputImage.getBytes(address, bytesPerRow: rowBytes,
                                    from: MTLRegionMake2D(0, y, size.x, 1), mipmapLevel: 0)
                                guard memcmp(address, buffers.contents().advanced(by: bytes + y * rowBytes), rowBytes) == 0
                                else { throw failure }
                            }
                        }
                        print("4K sparse output matched all rows at offset", offset, "including capture GPU work")
                    }
                    let duration = (frame.gpuEndTime - frame.gpuStartTime) * 1000
                    if reference { fixed = duration } else { measured = duration }
                }
                let a = buffers.contents().assumingMemoryBound(to: UInt8.self)
                let b = a.advanced(by: bytes)
                var hash = SHA256()
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: b, count: bytes))
                let digest = hash.finalize()
                guard previous != digest else { throw RenderError.badCommand("Repeated 4K output at \(offset)") }
                previous = digest
                digests.append(digest)
                if !scale {
                    guard memcmp(a, b, bytes) == 0 else { throw failure }
                    return
                }
                referenceTimes.append(fixed)
                scaledTimes.append(measured)
                var total = 0, large = 0
                for i in stride(from: 0, to: bytes, by: 4) {
                    let blue = abs(Int(a[i]) - Int(b[i]))
                    let green = abs(Int(a[i+1]) - Int(b[i+1]))
                    let red = abs(Int(a[i+2]) - Int(b[i+2]))
                    total += blue + green + red
                    if max(red, green, blue) > 32 { large += 1 }
                }
                let mean = Double(total) / Double(size.x * size.y * 3)
                let fraction = Double(large) / Double(size.x * size.y)
                print("4K offset", offset, "RGB MAE", mean, "fraction >32", fraction, "GPU ms", fixed, measured)
                guard total > 0, mean <= 3, fraction <= 0.02 else { throw failure }
                worstMean = max(worstMean, mean)
                worstFraction = max(worstFraction, fraction)
            }
        }
        guard scaledTimes.count == (tier == nil ? 16 : 24) else { throw failure }
        for (name, times) in [("3840x2160", referenceTimes), ("\(spatialSize.x)x\(spatialSize.y) spatial", scaledTimes)] {
            guard let stats = FrameStatistics(milliseconds: times, budget: 1000 / 60) else { throw failure }
            print(name, "GPU ms p50/p95/p99", stats.medianMilliseconds, stats.p95Milliseconds,
                  stats.p99Milliseconds, "over 16.67ms", stats.overBudget)
        }
        print(tier != nil ? "4K offscreen fixed starting tier, 24 spatial pairs, presented 0" :
              "4K offscreen forced transitions, 8 exact native pairs, 16 spatial pairs, presented 0",
              "worst RGB MAE", worstMean, "worst fraction >32", worstFraction)
        return digests
    }
    let digests = try compare()
    guard ledger.snapshot.liveLeaseCount == 0 else { throw failure }
    print(device.name, "peak ledger estimate", ledger.snapshot.peakEstimatedByteCount, "outstanding leases 0")
    if overlap { try verifyOverlappingBoarding(device, serial: digests) }
}

/// Two submissions must coexist before either can finish. Gate time is
/// deliberately unrepresentative, so report only parity and resource bounds.
@MainActor
private func verifyOverlappingBoarding(_ device: any MTLDevice, serial: [SHA256.Digest]) throws {
    let failure = InteractionSimulation.Failure.verificationFailed
    let cap = 640 << 20
    guard serial.count == 24, let event = device.makeSharedEvent(),
          let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
              maximumStagingEstimatedBytes: cap, maximumResidentEstimatedBytes: cap,
              maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
              maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 16)
    else { throw failure }
    let ledger = ResourceResidencyBudget(limits: limits)
    func replay() throws {
        let route = try SnapshotInteractionLab.driveReplay(controller: false, doors: true)
        guard let cut = route.firstIndex(where: { $0.driving }), cut >= 12, cut + 12 <= route.count
        else { throw failure }
        let scene = try VehicleTripScene(doors: true)
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: scene.meshes,
            budget: HomeScene.limits().rendererBudget, sharedBudget: ledger)
        let adaptive = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 0.000001, maximumFramesInFlight: 2, minimumScale: .threeQuarters)
        let size = SIMD2(3840, 2160), bytes = size.x * size.y * 4
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
            width: size.x, height: size.y, mipmapped: false)
        desc.storageMode = .private
        desc.usage = .renderTarget
        let estimate = max(bytes, device.heapTextureSizeAndAlign(descriptor: desc).size)
        guard estimate <= cap / 2,
              let color = ResourceResidencyEstimate(logicalByteCount: bytes * 2, estimatedByteCount: estimate * 2),
              let readback = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes)
        else { throw failure }
        let targetLease = try ledger.admit(color, to: .resident)
        let copyLease = try ledger.admit(readback, to: .staging)
        defer { withExtendedLifetime((targetLease, copyLease)) {} }
        let outputs = try (0..<2).map { _ -> any MTLTexture in
            guard let texture = device.makeTexture(descriptor: desc), texture.allocatedSize <= estimate
            else { throw failure }
            return texture
        }
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared),
              buffer.allocatedSize <= bytes else { throw failure }
        for pair in 0..<12 {
            try autoreleasepool {
                let value = UInt64(pair + 1)
                var frames = [SceneSnapshotFrame]()
                defer {
                    if event.signaledValue < value { event.signaledValue = value }
                    for frame in frames { frame.abandon() }
                }
                for slot in 0..<2 {
                    let offset = pair * 2 + slot - 12
                    let index = cut + offset
                    guard let snapshot = scene.snapshot(route[index], aspect: 16.0 / 9, frame: UInt64(index + 1),
                                                        cabin: offset >= 0) else { throw failure }
                    let frame = try renderer.beginFrame()
                    frames.append(frame)
                    try frame.wait(for: event, value: value)
                    let decision = try adaptive.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                        output: outputs[slot], frame: frame, reset: offset == -12 || offset == 0)
                    let reduced = pair % 6 >= 2
                    guard decision.input == (reduced ? SIMD2(2880, 1620) : size),
                          decision.mode == (reduced ? .spatial : .native) else { throw failure }
                    try frame.submit()
                }
                guard frames.allSatisfy({ $0.status != .completed && $0.status != .error }) else { throw failure }
                event.signaledValue = value
                for (slot, frame) in frames.enumerated() {
                    try frame.waitUntilCompleted()
                    guard frame.status == .completed else { throw failure }
                    let copy = try renderer.beginFrame()
                    try copy.withBlitCommandEncoder { blit in
                        blit.copy(from: outputs[slot], sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                            sourceSize: .init(width: size.x, height: size.y, depth: 1),
                            to: buffer, destinationOffset: 0, destinationBytesPerRow: size.x * 4,
                            destinationBytesPerImage: bytes)
                    }
                    try copy.submit()
                    try copy.waitUntilCompleted()
                    guard copy.status == .completed else { throw failure }
                    var hash = SHA256()
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.contents(), count: bytes))
                    guard hash.finalize() == serial[pair * 2 + slot] else {
                        throw RenderError.badCommand("Overlapping 4K image mismatch at pair \(pair), slot \(slot)")
                    }
                }
            }
        }
    }
    try replay()
    guard ledger.snapshot.liveLeaseCount == 0 else { throw failure }
    print("4K offscreen 12 gated pairs, 24 serial matches, presented 0, peak ledger estimate",
          ledger.snapshot.peakEstimatedByteCount, "outstanding leases 0")
}

/// Force one denied replacement in each direction. Only the lab waits for dwell and readback.
@MainActor
private func verifyTierRecovery(_ initial: AdaptiveResolution.Tier, renderer: SceneSnapshotRenderer,
                                ledger: ResourceResidencyBudget, snapshot: RenderSceneSnapshot,
                                output: any MTLTexture, buffers: any MTLBuffer) throws {
    let failure = InteractionSimulation.Failure.verificationFailed
    let replacement: AdaptiveResolution.Tier = initial == .quality ? .balanced : .quality
    let streak = initial == .quality ? 4 : 30
    let size = SIMD2(output.width, output.height), bytes = size.x * size.y * 4
    let view = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
        budgetMilliseconds: initial == .quality ? 0.000001 : 1000, maximumFramesInFlight: 1,
        profile: .reconstructed4K(initial: initial))

    func draw(_ tier: AdaptiveResolution.Tier, rejected: Bool = false) throws {
        try autoreleasepool {
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let decision = try view.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                                           output: output, frame: frame)
            guard decision.mode == .spatial, decision.input == tier.size, decision.output == size,
                  decision.rejectedReplacement == (rejected ? replacement.size : nil)
            else { throw RenderError.badCommand("Unexpected tier during pressure check: \(decision)") }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed, frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime
            else { throw failure }
        }
    }

    try draw(initial)
    try readBoardingOutput(renderer, output, buffers, offset: 0)
    for _ in 1..<streak { try draw(initial) }
    let before = ledger.snapshot
    // Leave enough room for a scaler output but never the complete replacement.
    let occupied = ledger.limits.maximumTotalEstimatedBytes - before.currentEstimatedByteCount - (70 << 20)
    guard occupied > 0, let charge = ResourceResidencyEstimate(logicalByteCount: occupied,
        estimatedByteCount: occupied) else { throw failure }
    let blocker = try ledger.admit(charge, to: .resident)
    Thread.sleep(forTimeInterval: AdaptiveResolution.minimumDwellSeconds)
    try draw(initial, rejected: true)
    try readBoardingOutput(renderer, output, buffers, offset: bytes)
    let first = buffers.contents(), second = first.advanced(by: bytes)
    guard memcmp(first, second, bytes) == 0, ledger.release(blocker),
          ledger.snapshot.liveLeaseCount == before.liveLeaseCount,
          ledger.snapshot.currentEstimatedByteCount == before.currentEstimatedByteCount else { throw failure }
    for _ in 1..<streak { try draw(initial) }
    Thread.sleep(forTimeInterval: AdaptiveResolution.minimumDwellSeconds)
    try draw(replacement)
    try readBoardingOutput(renderer, output, buffers, offset: bytes)
    guard memcmp(first, second, bytes) != 0 else { throw failure }
    print("4K offscreen retained", initial, "byte-exact after denied replacement, recovered", replacement,
          "presented 0")
}

@MainActor
private func readBoardingOutput(_ renderer: SceneSnapshotRenderer, _ output: any MTLTexture,
                                _ buffers: any MTLBuffer, offset: Int) throws {
    let copy = try renderer.beginFrame()
    defer { copy.abandon() }
    try copy.withBlitCommandEncoder { blit in
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
            sourceSize: .init(width: output.width, height: output.height, depth: 1),
            to: buffers, destinationOffset: offset, destinationBytesPerRow: output.width * 4,
            destinationBytesPerImage: output.width * output.height * 4)
    }
    try copy.submit()
    try copy.waitUntilCompleted()
    guard copy.status == .completed else { throw InteractionSimulation.Failure.verificationFailed }
}

/// Scripted pressure exercises the public host controls on the same boarding scene.
@MainActor
private func verifyPressureGate(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                                snapshot: RenderSceneSnapshot, output: any MTLTexture, useMonitor: Bool,
                                useDevicePressure: Bool) throws {
    let failure = InteractionSimulation.Failure.verificationFailed
    let controls = try makePressureGateControls(ledger)
    let resolution = try controls.makeResolution(renderer: renderer)
    let threshold = ResourcePressurePolicy.ByteThresholds(lowWaterBytes: 100, warningBytes: 200, criticalBytes: 300)!
    let syntheticLedger = ResourceResidencyBudget(limits: ledger.limits)
    let config = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits, engineEstimateThresholds: threshold,
        maximumOptionalAdmissionEstimatedBytes: 0, maximumResidencyReductionEstimatedBytes: 0,
        minimumRecoverySamples: 1, recoveryCooldownNanoseconds: 0, observesSystemPressure: true)!
    var policy = ResourcePressurePolicy(configuration: config)
    var first = true
    func draw(_ expected: AdaptiveResolution.Tier) throws {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let decision = try controls.encode(resolution, snapshot: snapshot, view: SnapshotLabScene.viewID,
                                           output: output, frame: frame)
        guard decision.mode == .spatial, decision.input == expected.size, decision.rejectedReplacement == nil,
              first || (decision.previousGPUTimeMS.map { $0 > 0 && $0 < 450 } ?? false)
        else { throw failure }
        first = false
        try frame.submit()
        controls.submitted(decision)
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw failure }
    }
    func update(_ state: ResourcePressurePolicy.SystemPressure) {
        let now = DispatchTime.now().uptimeNanoseconds
        let decision = policy.evaluate(.init(residency: syntheticLedger.snapshot, systemPressure: state,
                                             monotonicTimeNanoseconds: now))
        controls.setPressureDecision(decision, maximumAgeNanoseconds: 60_000_000_000)
    }
    // The real ledger is above the deliberately tiny engine threshold, so a separate
    // empty ledger supplies the synthetic pressure signal. Rendering still uses its own ledger.
    var monitor: NativeResourcePressureMonitor?
    var pressureLease: ResourceResidencyLease?
    var pressureBuffer: (any MTLBuffer)?
    var metalBase: UInt64 = 0
    var metalHigh: UInt64 = 0
    var ledgerBase: UInt64 = 0
    var leaseBase = 0
    if useMonitor || useDevicePressure {
        // Establish the complete balanced generation before fixing this lab's budgets.
        try draw(.balanced)
        let baseline = UInt64(ledger.snapshot.currentEstimatedByteCount)
        ledgerBase = baseline
        leaseBase = ledger.snapshot.liveLeaseCount
        let engine = ResourcePressurePolicy.ByteThresholds(lowWaterBytes: baseline + (8 << 20),
            warningBytes: baseline + (24 << 20), criticalBytes: baseline + (96 << 20))!
        metalBase = UInt64(renderer.device.currentAllocatedSize)
        let metal = useDevicePressure
            ? ResourcePressurePolicy.ByteThresholds(lowWaterBytes: metalBase + (4 << 20),
                warningBytes: metalBase + (8 << 20), criticalBytes: metalBase + (12 << 20))!
            : ResourcePressurePolicy.ByteThresholds(lowWaterBytes: metalBase + (256 << 20),
                warningBytes: metalBase + (512 << 20), criticalBytes: metalBase + (1024 << 20))!
        guard let measured = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits,
            engineEstimateThresholds: engine, maximumOptionalAdmissionEstimatedBytes: 0,
            maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 1,
            recoveryCooldownNanoseconds: 0, metalAllocationThresholds: metal, observesSystemPressure: false)
        else { throw failure }
        monitor = NativeResourcePressureMonitor(budget: ledger, configuration: measured, device: renderer.device)
        if useDevicePressure {
            guard let initial = monitor?.observe(), initial.decision.status == .withinBudget,
                  initial.decision.activeSignals.isEmpty, initial.decision.missingSignals.isEmpty,
                  initial.residency.metalDeviceAllocationBytes.map({ $0 <= metalBase + (4 << 20) }) == true
            else { throw failure }
            pressureBuffer = renderer.device.makeBuffer(length: 16 << 20, options: .storageModeShared)
            guard pressureBuffer != nil, UInt64(ledger.snapshot.currentEstimatedByteCount) == baseline
            else { throw failure }
        } else {
            let bytes = 48 << 20
            pressureLease = try ledger.admit(ResourceResidencyEstimate(logicalByteCount: bytes,
                estimatedByteCount: bytes)!, to: .resident)
        }
        guard let observation = monitor?.observe(), observation.decision.status == .pressureDetected,
              !useDevicePressure || (observation.residency.currentEstimatedByteCount == Int(ledgerBase)
                  && observation.residency.liveLeaseCount == leaseBase),
              !useDevicePressure || (observation.residency.metalDeviceAllocationBytes.map { $0 >= metalBase + (12 << 20) } ?? false),
              observation.decision.priority == (useDevicePressure ? .critical : .warning),
              observation.decision.activeSignals == (useDevicePressure ? .metalAllocation : .engineEstimate),
              observation.decision.missingSignals.isEmpty else { throw failure }
        metalHigh = observation.residency.metalDeviceAllocationBytes ?? 0
        controls.setPressureDecision(observation.decision, maximumAgeNanoseconds: 60_000_000_000)
    } else {
        update(.warning)
    }
    for _ in 0..<31 { try draw(.balanced) }
    Thread.sleep(forTimeInterval: AdaptiveResolution.minimumDwellSeconds)
    try draw(.balanced)
    if useMonitor || useDevicePressure {
        let decision: ResourcePressurePolicy.Decision
        if useDevicePressure {
            guard UInt64(ledger.snapshot.currentEstimatedByteCount) == ledgerBase,
                  ledger.snapshot.liveLeaseCount == leaseBase else { throw failure }
            let start = withExtendedLifetime(pressureBuffer) { ContinuousClock.now }
            let deadline = start + .seconds(2)
            pressureBuffer = nil
            while UInt64(renderer.device.currentAllocatedSize) > metalBase + (4 << 20) {
                guard ContinuousClock.now < deadline else { throw failure }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard let observation = monitor?.observe() else { throw failure }
            let sampledAt = ContinuousClock.now
            guard sampledAt <= deadline, observation.decision.status == .withinBudget,
                  observation.residency.currentEstimatedByteCount == Int(ledgerBase),
                  observation.residency.liveLeaseCount == leaseBase,
                  observation.residency.metalDeviceAllocationBytes.map({ $0 <= metalBase + (4 << 20) }) == true
            else { throw failure }
            print("Metal allocation bytes baseline", metalBase, "pressure", metalHigh,
                  "recovered", observation.residency.metalDeviceAllocationBytes!,
                  "recovery", start.duration(to: sampledAt), "ledger bytes", ledgerBase)
            decision = observation.decision
        } else {
            guard let pressureLease, ledger.release(pressureLease), let sample = monitor?.sample(),
                  sample.status == .withinBudget else { throw failure }
            decision = sample
        }
        controls.setPressureDecision(decision, maximumAgeNanoseconds: 60_000_000_000)
        monitor?.stop()
    } else {
        update(.normal)
        // A missing pressure decision must break an almost complete recovery streak.
        for _ in 0..<29 { try draw(.balanced) }
        controls.setPressureDecision(nil, maximumAgeNanoseconds: 60_000_000_000)
        try draw(.balanced)
        update(.normal)
    }
    for _ in 0..<29 { try draw(.balanced) }
    try draw(.quality)
    print(useDevicePressure ? "Native monitor Metal allocation critical and recovery passed, presented 0" :
          useMonitor ? "Native monitor reservation warning and recovery passed, presented 0" :
          "Scripted warning retained balanced tier, fresh normal restored quality, presented 0")
}

@MainActor
private func makePressureGateControls(_ ledger: ResourceResidencyBudget) throws -> NativeAdaptiveScene {
    guard let controls = NativeAdaptiveScene(rendererBudget: try HomeScene.limits().rendererBudget,
        sharedBudget: ledger, budgetMilliseconds: 1000, maximumFramesInFlight: 1,
        profile: .reconstructed4K(initial: .balanced)) else { throw RenderError.resources }
    return controls
}
