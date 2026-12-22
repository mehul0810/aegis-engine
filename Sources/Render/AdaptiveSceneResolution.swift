import AegisCore
import Darwin
import Metal
import MetalFX

/// One serial, opaque HDR view. The caller can encode native UI after the resolve,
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
    }

    private let renderer: SceneSnapshotRenderer
    private let ledger: ResourceResidencyBudget
    private let tone: ToneMapPass
    private let supported: Bool
    private var policy: AdaptiveResolution
    private var native: Targets?
    private var scaled: Targets?
    private var previous: SceneSnapshotFrame.Observation?
    private var denied = false

    public convenience init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, style: ToneMapPass.Style = .reference) throws {
        try self.init(renderer: renderer, ledger: ledger, budgetMilliseconds: budgetMilliseconds,
                      minimumScale: .half, style: style)
    }

    public init(renderer: SceneSnapshotRenderer, ledger: ResourceResidencyBudget,
                budgetMilliseconds: Double, minimumScale: AdaptiveResolution.MinimumScale,
                style: ToneMapPass.Style = .reference) throws {
        guard renderer.colorPixelFormat == ToneMapPass.sceneFormat,
              let policy = AdaptiveResolution(budgetMilliseconds: budgetMilliseconds, minimumScale: minimumScale)
        else { throw Failure.invalidConfiguration }
        self.renderer = renderer
        self.ledger = ledger
        self.policy = policy
        supported = MTLFXSpatialScalerDescriptor.supportsDevice(renderer.device)
        tone = try ToneMapPass(device: renderer.device, style: style)
    }

    /// Retry a rejected scaler or invalidate feedback on a camera cut. Resize is
    /// transactional. On failure abandon this frame and retry the old output size.
    public func encode(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       output: any MTLTexture, frame: SceneSnapshotFrame,
                       spatialEnabled: Bool = true, allowIncrease: Bool = true,
                       reset: Bool = false) throws -> Decision {
        let size = SIMD2(output.width, output.height)
        guard output.device === renderer.device, output.textureType == .type2D,
              output.pixelFormat == ToneMapPass.outputFormat, output.sampleCount == 1,
              output.usage.contains(.renderTarget), output.storageMode != .memoryless,
              (1...4096).contains(size.x), (1...4096).contains(size.y),
              size.x * size.y <= 8_388_608 else { throw Failure.invalidOutput }
        var elapsed: Double?
        var restart = reset || native?.size != size
        if let last = previous {
            if last.wasAbandoned || last.status == .error {
                restart = true
                self.scaled = nil
            } else {
                guard last.status == .completed else { throw Failure.busy }
                let start = last.gpuStartTime, end = last.gpuEndTime
                if !restart, start > 0, end > start, end.isFinite { elapsed = (end - start) * 1000 }
            }
        }
        try frame.validateEncoding(for: renderer)
        // Stage the whole decision. A rejected snapshot must not evict a working size.
        let nextNative: Targets
        if let native, native.size == size {
            nextNative = native
        } else {
            nextNative = try Targets(renderer.device, size, output: size, ledger: ledger)
        }
        var policy = self.policy
        var denied = self.denied
        var scaled = self.scaled
        if restart {
            policy.reset()
            denied = false
            scaled = nil
        }
        let available = supported && spatialEnabled
        if let input = policy.input(width: size.x, height: size.y, spatialAvailable: available,
                                    previousGPUTimeMS: elapsed, allowIncrease: allowIncrease) {
            if scaled?.size != input {
                do {
                    scaled = try Targets(renderer.device, input, output: size, ledger: ledger)
                } catch {
                    policy.rejectScaler()
                    denied = true
                    scaled = nil
                }
            }
        } else {
            scaled = nil
        }
        let targets = scaled ?? nextNative
        let mode: Mode = denied ? .denied : !available ? .unavailable : scaled == nil ? .native : .spatial
        try renderer.encode(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: targets.pass, frame: frame)
        do {
            try frame.resolveAdaptiveScene(owner: targets, input: targets.color, scaler: targets.scaler,
                                           tone: tone, output: output)
        } catch {
            frame.abandon()
            // A scaler referenced by an abandoned command must never be reused.
            if targets.scaler != nil {
                self.scaled = nil
                self.policy.rejectScaler()
                self.denied = true
                previous = nil
            }
            throw error
        }
        self.native = nextNative
        self.scaled = scaled
        self.policy = policy
        self.denied = denied
        previous = frame.observation
        return Decision(input: targets.size, output: size, mode: mode, previousGPUTimeMS: elapsed)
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
