import AegisCore
import Darwin
import Metal
import MetalFX

/// One opaque HDR view encoded on a single thread. The caller can encode native UI after the resolve,
/// then submit or abandon the frame. Use a dedicated frame for meaningful GPU timing.
public final class AdaptiveSceneResolution {
    public enum Failure: Error, Equatable {
        case invalidConfiguration, invalidOutput, busy, allocation, resolve
    }

    public enum Mode: Equatable, Sendable {
        case native, spatial, unavailable, denied
    }

    public struct Decision: Sendable {
        public let input: SIMD2<Int>
        public let output: SIMD2<Int>
        public let mode: Mode
        public let previousGPUTimeMS: Double?
        /// A failed tier replacement. The input and mode still describe the rendered frame.
        public internal(set) var rejectedReplacement: SIMD2<Int>? = nil
    }

    private let renderer: SceneSnapshotRenderer
    private let ledger: ResourceResidencyBudget
    private let tone: ToneMapPass
    private let supported: Bool
    private var policy: AdaptiveResolution
    private enum Feedback { case active, reportOnly, stale }

    private struct Submission {
        let observation: SceneSnapshotFrame.Observation
        let output: ObjectIdentifier
        var feedback: Feedback
    }

    private let capacity: Int
    private var nextSlot = 0
    private var pending: [Submission] = []
    private var native: [Targets] = []
    private var prepared: [Targets] = []
    private var scaled: [Targets] = []
    private var denied = false

    public convenience init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, style: ToneMapPass.Style = .reference) throws {
        try self.init(renderer: renderer, ledger: ledger, budgetMilliseconds: budgetMilliseconds,
                      minimumScale: .half, style: style)
    }

    public convenience init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, minimumScale: AdaptiveResolution.MinimumScale,
                style: ToneMapPass.Style = .reference) throws {
        try self.init(renderer: renderer, ledger: ledger, budgetMilliseconds: budgetMilliseconds,
                      maximumFramesInFlight: 1, minimumScale: minimumScale, style: style)
    }

    /// Preflight a full set of private attachments per generation. Submit each
    /// frame before encoding the next and use distinct, nonaliasing destinations.
    public convenience init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, maximumFramesInFlight: Int,
                minimumScale: AdaptiveResolution.MinimumScale = .half,
                style: ToneMapPass.Style = .reference) throws {
        try self.init(renderer: renderer, ledger: ledger, budgetMilliseconds: budgetMilliseconds,
                      maximumFramesInFlight: maximumFramesInFlight,
                      profile: .automatic(minimumScale: minimumScale), style: style)
    }

    public init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, maximumFramesInFlight: Int,
                profile: AdaptiveResolution.Profile,
                style: ToneMapPass.Style = .reference) throws {
        guard (1...SceneSnapshotRenderer.framesInFlight).contains(maximumFramesInFlight),
              renderer.colorPixelFormat == ToneMapPass.sceneFormat,
              let policy = AdaptiveResolution(budgetMilliseconds: budgetMilliseconds, profile: profile)
        else { throw Failure.invalidConfiguration }
        capacity = maximumFramesInFlight
        pending.reserveCapacity(capacity)
        self.renderer = renderer
        self.ledger = ledger
        self.policy = policy
        supported = MTLFXSpatialScalerDescriptor.supportsDevice(renderer.device)
        tone = try ToneMapPass(device: renderer.device, style: style)
    }

    private func validatedSize(_ output: any MTLTexture) throws -> SIMD2<Int> {
        let size = SIMD2(output.width, output.height)
        guard output.device === renderer.device, output.textureType == .type2D,
              output.pixelFormat == ToneMapPass.outputFormat, output.sampleCount == 1,
              output.usage.contains(.renderTarget), output.storageMode != .memoryless,
              (1...4096).contains(size.x), (1...4096).contains(size.y),
              size.x * size.y <= 8_388_608 else { throw Failure.invalidOutput }
        return size
    }

    // Views of the same resource must not bypass the active-output guard.
    // Conservatively treat even disjoint subresource views as aliases.
    // Distinct texture objects imported around the same external storage
    // still require caller-owned exclusivity, as do externally managed heaps.
    package static func destinationIdentity(_ output: any MTLTexture) -> ObjectIdentifier? {
        var root = output
        var depth = 0
        while let parent = root.parent {
            guard depth < 16, parent.device === output.device else { return nil }
            root = parent
            depth += 1
        }
        if let buffer = root.buffer { return ObjectIdentifier(buffer) }
        return ObjectIdentifier(root)
    }

    private func generation(_ input: SIMD2<Int>, output: SIMD2<Int>) throws -> [Targets] {
        try (0..<capacity).map { _ in
            try Targets(renderer.device, input, output: output, ledger: ledger)
        }
    }

    // Reserve the mandatory generation before the host drains game input.
    // The caller discards staging even when the provider skips a frame.
    package func prepareNativeOutput(_ output: any MTLTexture) throws {
        let size = try validatedSize(output)
        if native.first?.size != size {
            prepared = try generation(size, output: size)
        }
    }

    package func discardPreparedOutput() { prepared = [] }

    /// Retry a rejected scaler or invalidate feedback on a camera cut. Resize is
    /// transactional. On failure abandon this frame and retry the old output size.
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       output: any MTLTexture, frame: SceneSnapshotFrame,
                       spatialEnabled: Bool = true, allowIncrease: Bool = true,
                       reset: Bool = false) throws -> Decision {
        let size = try validatedSize(output)
        // Consume only a completed prefix, in submission order. Until encoding
        // succeeds, a failed resize or invalid view must leave feedback untouched.
        guard let destination = Self.destinationIdentity(output) else { throw Failure.invalidOutput }
        var invalidateScalers = false
        var retired = 0
        var restart = reset || native.first?.size != size
        for entry in pending {
            let observation = entry.observation
            let status = observation.status
            if observation.wasAbandoned || status == .error {
                // An abandoned scaler can still hold a never-enqueued command.
                invalidateScalers = true
                restart = true
            } else if status != .completed {
                break
            }
            retired += 1
        }
        let active = pending.dropFirst(retired)
        guard active.count < capacity,
              active.allSatisfy({ $0.output != destination && $0.observation.status != .notEnqueued })
        else { throw Failure.busy }
        try frame.validateEncoding(for: renderer)
        let nextNative: [Targets]
        if native.first?.size == size {
            nextNative = native
        } else if prepared.first?.size == size {
            nextNative = prepared
        } else {
            nextNative = try generation(size, output: size)
        }
        var policy = self.policy
        var denied = self.denied
        var available = supported && spatialEnabled
        var resetPolicy = true
        if case .reconstructed4K = policy.profile {
            available = available && size == SIMD2(3840, 2160)
            resetPolicy = native.first?.size != size || denied
            if available && scaled.isEmpty && !denied { restart = true }
        }
        // Both profiles may retain an admitted spatial generation if a
        // same-output replacement fails. Never reuse invalidated scalers.
        let preserveTier = available && !invalidateScalers && !scaled.isEmpty && native.first?.size == size
        var elapsed: Double?
        var requested = scaled.first?.size
        if !restart, let last = pending.prefix(retired).last, last.feedback != .stale {
            elapsed = Self.duration(last.observation)
        }
        if restart || !available {
            if restart {
                // A cut invalidates timings, but cannot bypass the tier dwell or switch limit.
                // Re-enabling a scaler must not bypass pressure by resetting to quality.
                if resetPolicy { policy.reset() }
                denied = false
            }
            requested = policy.input(width: size.x, height: size.y, spatialAvailable: available,
                                     previousGPUTimeMS: nil)
        } else {
            for entry in pending.prefix(retired) where entry.feedback == .active {
                elapsed = Self.duration(entry.observation)
                requested = policy.input(width: size.x, height: size.y, spatialAvailable: true,
                                         previousGPUTimeMS: elapsed, allowIncrease: allowIncrease)
                // Further samples describe the old workload, even if already complete.
                if requested != scaled.first?.size { break }
            }
        }
        var nextScaled: [Targets] = []
        var rejectedReplacement: SIMD2<Int>?
        if let requested {
            do {
                nextScaled = !invalidateScalers && requested == scaled.first?.size
                    ? scaled : try generation(requested, output: size)
            } catch {
                if preserveTier && !restart && requested != scaled.first?.size {
                    // Only a replacement failed. The current scalers still own valid slots.
                    nextScaled = scaled
                    rejectedReplacement = requested
                    policy = self.policy
                    policy.deferReplacement()
                } else {
                    policy.rejectScaler()
                    denied = true
                }
            }
        }
        let targets = nextScaled.isEmpty ? nextNative[nextSlot] : nextScaled[nextSlot]
        let mode: Mode = denied ? .denied : !available ? .unavailable : nextScaled.isEmpty ? .native : .spatial
        targets.pass.colorAttachments[0].clearColor = sceneBackground(snapshot.atmospheres[viewIdentifier],
            fallback: MTLClearColorMake(0, 0, 0, 1))
        try renderer.encode(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: targets.pass, frame: frame)
        do {
            try frame.resolveAdaptiveScene(owner: targets, input: targets.color, scaler: targets.scaler,
                                           tone: tone, output: output)
        } catch {
            frame.abandon()
            // A scaler referenced by an abandoned command must never be reused.
            if targets.scaler != nil {
                self.scaled = []
                self.policy.rejectScaler()
                self.denied = true
                discardTimings()
            }
            throw error
        }
        self.native = nextNative
        pending.removeFirst(retired)
        if restart || !available || rejectedReplacement != nil || nextScaled.first?.size != scaled.first?.size {
            discardTimings()
        }
        self.scaled = nextScaled
        self.policy = policy
        self.denied = denied
        pending.append(Submission(observation: frame.observation, output: destination,
                                  feedback: available && !denied ? .active : .reportOnly))
        nextSlot = (nextSlot + 1) % capacity
        return Decision(input: targets.size, output: size, mode: mode, previousGPUTimeMS: elapsed,
                        rejectedReplacement: rejectedReplacement)
    }

    /// Read only after successful completion of the exact command that owns this pair.
    package final class Sample: @unchecked Sendable {
        package let internalImage: any MTLTexture
        package let outputImage: any MTLTexture
        private let lease: ResourceResidencyLease

        fileprivate init?(device: any MTLDevice, ledger: ResourceResidencyBudget, size: SIMD2<Int>) {
            // Two shared surfaces, rounded for driver alignment. Reject larger allocations.
            let bytes = (size.x * size.y + 3840 * 2160) * 4
            let limit = bytes + (2 << 20)
            guard let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: limit),
                  let charge = try? ledger.admit(estimate, to: .staging) else { return nil }
            func make(_ width: Int, _ height: Int) -> (any MTLTexture)? {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
                    width: width, height: height, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = .renderTarget
                return device.makeTexture(descriptor: descriptor)
            }
            guard let input = make(size.x, size.y), let output = make(3840, 2160),
                  input.allocatedSize <= limit, output.allocatedSize <= limit - input.allocatedSize
            else { return nil }
            internalImage = input
            outputImage = output
            lease = charge
        }
    }

    /// Resolve the most recently encoded spatial pair before submitting that frame.
    /// The displayed resolve has already been encoded. No drawable access is required.
    package func sample(_ frame: SceneSnapshotFrame) -> Sample? {
        guard case .reconstructed4K = policy.profile, let entry = pending.last, !scaled.isEmpty else { return nil }
        let targets = scaled[(nextSlot + capacity - 1) % capacity]
        guard let scaler = targets.scaler,
              let pair = Sample(device: renderer.device, ledger: ledger, size: targets.size),
              (try? frame.sampleAdaptiveScene(pair, observation: entry.observation,
                  input: targets.color, scaled: scaler.output, tone: tone)) == true else { return nil }
        return pair
    }

    private static func duration(_ observation: SceneSnapshotFrame.Observation) -> Double? {
        let start = observation.gpuStartTime, end = observation.gpuEndTime
        return start > 0 && end > start && end.isFinite ? (end - start) * 1000 : nil
    }

    private func discardTimings() {
        for index in pending.indices { pending[index].feedback = .stale }
    }

    private final class Targets {
        let size: SIMD2<Int>
        let pass = MTLRenderPassDescriptor()
        let color: any MTLTexture
        let scaler: HDRSpatialUpscalePass?
        private let reservations: [ResourceResidencyLease]

        init(_ device: any MTLDevice, _ size: SIMD2<Int>, output: SIMD2<Int>,
             ledger: ResourceResidencyBudget) throws {
            var charges = [ResourceResidencyLease]()
            func allocate(_ descriptor: MTLTextureDescriptor) throws -> any MTLTexture {
                let bytes = descriptor.width * descriptor.height * (descriptor.pixelFormat == .depth32Float ? 4 : 8)
                let heap = device.heapTextureSizeAndAlign(descriptor: descriptor).size
                let page = Int(getpagesize())
                guard heap > 0, heap <= Int.max - page else { throw Failure.allocation }
                let limit = max(bytes, (heap + page - 1) / page * page)
                guard let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: limit)
                else { throw Failure.allocation }
                charges.append(try ledger.admit(estimate, to: .resident))
                guard let texture = device.makeTexture(descriptor: descriptor), texture.allocatedSize <= limit
                else { throw Failure.allocation }
                return texture
            }
            self.size = size
            scaler = size == output ? nil : try HDRSpatialUpscalePass(device: device,
                inputWidth: size.x, inputHeight: size.y, outputWidth: output.x, outputHeight: output.y,
                maximumOutputBytes: 64 << 20, allocate: allocate)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                width: size.x, height: size.y, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.renderTarget, .shaderRead, scaler?.requiredInputUsage ?? []]
            color = try allocate(descriptor)
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            descriptor.pixelFormat = .depth32Float
            descriptor.usage = .renderTarget
            pass.depthAttachment.texture = try allocate(descriptor)
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1
            reservations = charges
        }
    }
}
