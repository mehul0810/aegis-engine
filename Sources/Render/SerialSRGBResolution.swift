import AegisCore
import Metal

/// Opt-in, serial, SDR output. The scene callback must complete its GPU work
/// before returning. Resolve consumes one completed sample, never a prediction
/// or the duration of readback, encoding or presentation.
@MainActor
package final class SerialSRGBResolution {
    package enum Mode: String { case native, metal4, adaptive }
    package enum Failure: Error { case configuration, unsupported, pressure, allocation, resolve, busy }
    package enum Reason: String { case native, unsupported, pressure, allocation, timing, forced, scaled, rejected, retried }
    package struct Frame {
        // Keep leases live even if the caller drops the resolver before readback.
        fileprivate let owner: AnyObject
        package let texture: any MTLTexture
        package let input: SIMD2<Int>
        package let sceneMS: Double?
        package let scaleMS: Double?
        package let reason: Reason
        package var gpuMS: Double? {
            guard let sceneMS else { return nil }
            if reason == .scaled || reason == .forced {
                guard let scaleMS else { return nil }
                return sceneMS + scaleMS
            }
            return sceneMS
        }
    }

    private let device: any MTLDevice
    private let ledger: ResourceResidencyBudget
    private let native: Targets
    private let permitted: Bool
    private var policy: AdaptiveResolution
    private var scaled: Targets?
    private var previous: Double?
    private var previousMode: Mode?
    private var rejected = false
    private var encoding = false

    package init(device: any MTLDevice, ledger: ResourceResidencyBudget, output: SIMD2<Int>,
                 budgetMilliseconds: Double, metal4Supported: Bool) throws {
        guard (128...4096).contains(output.x), (72...4096).contains(output.y),
              output.x.isMultiple(of: 4), output.y.isMultiple(of: 4),
              output.x * output.y <= 8_388_608,
              let policy = AdaptiveResolution(budgetMilliseconds: budgetMilliseconds, minimumScale: .threeQuarters)
        else { throw Failure.configuration }
        self.device = device
        self.ledger = ledger
        self.policy = policy
        permitted = metal4Supported
        native = try Targets(device, input: output, output: output, ledger: ledger, allowance: .max)
    }

    /// The output can be read synchronously until the next draw. Pressure
    /// is sampled by the caller for this frame only. Loss of telemetry or
    /// denial drops optional targets and clears the timing streaks.
    package func draw(mode: Mode, admission: ResourcePressurePolicy.OptionalAdmission?,
                      scene: (MTLRenderPassDescriptor) throws -> Double?) throws -> Frame {
        guard !encoding else { throw Failure.busy }
        encoding = true
        defer { encoding = false }
        if previousMode != mode {
            policy.reset()
            previous = nil
            previousMode = mode
        }
        let prior = previous
        previous = nil
        let size = native.input
        func full(_ reason: Reason) throws -> Frame {
            // A second draw after a failed resolve has no complete GPU sample.
            // A callback may replace an attachment even if it throws.
            // Restore our own target for the next request in either case.
            defer { native.pass.colorAttachments[0].texture = native.color }
            let elapsed = try scene(native.pass)
            guard native.pass.colorAttachments[0].texture === native.color else { throw Failure.resolve }
            let time = reason == .retried ? nil : Self.valid(elapsed)
            previous = time
            return Frame(owner: native, texture: native.color, input: size, sceneMS: time, scaleMS: nil, reason: reason)
        }
        let limit: UInt64
        if case .allow(let bytes) = admission { limit = bytes } else { limit = 0 }
        guard mode != .native else {
            // A native control in the paired trial can reuse the warm scaler
            // for the next comparison while optional work remains permitted.
            if limit == 0 { scaled = nil }
            return try full(.native)
        }
        guard permitted && !rejected else {
            if mode == .metal4 { throw Failure.unsupported }
            return try full(rejected ? .rejected : .unsupported)
        }
        guard limit > 0 else {
            scaled = nil
            policy.reset()
            if mode == .metal4 { throw Failure.pressure }
            return try full(.pressure)
        }
        var candidate = policy
        if mode == .adaptive, candidate.input(width: size.x, height: size.y, spatialAvailable: true,
                                           previousGPUTimeMS: prior) == nil {
            policy = candidate
            return try full(.timing)
        }
        let target: Targets
        do {
            if scaled == nil {
                let reduced = SIMD2(size.x / 4 * 3, size.y / 4 * 3)
                scaled = try Targets(device, input: reduced, output: size, ledger: ledger, allowance: limit)
            }
            guard let scaled else { throw Failure.allocation }
            target = scaled
        } catch {
            let failure = error as? Failure ?? (error is ResourceResidencyBudgetError ? .pressure : .allocation)
            if mode == .metal4 { throw failure }
            policy.deferReplacement()
            return try full(failure == .pressure ? .pressure : .allocation)
        }
        policy = candidate
        let time = Self.valid(try scene(target.pass))
        do {
            let (image, duration) = try target.finish()
            let frame = Frame(owner: target, texture: image, input: target.input, sceneMS: time, scaleMS: Self.valid(duration),
                              reason: mode == .metal4 ? .forced : .scaled)
            previous = frame.gpuMS
            return frame
        } catch {
            // On timeout, the completion handler holds the entire old
            // generation, including its leases. Do not draw into it again.
            scaled = nil
            rejected = true
            policy.rejectScaler()
            if mode == .metal4 { throw Failure.resolve }
            return try full(.retried)
        }
    }

    private static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private final class Targets {
        let input: SIMD2<Int>
        let pass = MTLRenderPassDescriptor()
        let color: any MTLTexture
        private let reservations: [ResourceResidencyLease]
        private let resolve: ((any MTLTexture, AnyObject) throws -> (any MTLTexture, Double?))?

        init(_ device: any MTLDevice, input: SIMD2<Int>, output: SIMD2<Int>,
             ledger: ResourceResidencyBudget, allowance: UInt64) throws {
            self.input = input
            var charges = [ResourceResidencyLease]()
            var remaining = allowance
            func allocate(_ size: SIMD2<Int>, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.x,
                                                                          height: size.y, mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = usage
                let bytes = size.x * size.y * 4
                let heap = device.heapTextureSizeAndAlign(descriptor: descriptor).size
                let page = Int(getpagesize())
                guard heap > 0, heap <= Int.max - page else { throw Failure.allocation }
                let limit = max(bytes, (heap + page - 1) / page * page)
                guard remaining >= UInt64(limit) else { throw Failure.pressure }
                guard let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: limit)
                else { throw Failure.allocation }
                charges.append(try ledger.admit(estimate, to: .resident))
                remaining -= UInt64(limit)
                guard let texture = device.makeTexture(descriptor: descriptor), texture.allocatedSize <= limit
                else { throw Failure.allocation }
                return texture
            }
            var usage: MTLTextureUsage = [.renderTarget, .shaderRead]
            if input == output {
                resolve = nil
            } else {
                guard #available(macOS 26.0, *) else { throw Failure.unsupported }
                let minimum = output.x * output.y * 4 + input.x * input.y * 8
                guard allowance >= UInt64(minimum) else { throw Failure.pressure }
                let scaler = try SerialMetal4SpatialPass(device: device, inputWidth: input.x, inputHeight: input.y,
                    outputWidth: output.x, outputHeight: output.y, maximumOutputBytes: output.x * output.y * 4,
                    colorMode: .perceptualSRGB)
                usage.formUnion(scaler.requiredInputUsage)
                let target = try allocate(output, .bgra8Unorm_srgb, [.shaderRead, scaler.requiredOutputUsage])
                resolve = { source, owner in
                    try scaler.resolve(source: source, into: target, keeping: owner)
                    return (target, scaler.lastGPUTimeMS)
                }
            }
            color = try allocate(input, .bgra8Unorm_srgb, usage)
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.depthAttachment.texture = try allocate(input, .depth32Float, .renderTarget)
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1
            reservations = charges
        }

        func finish() throws -> (any MTLTexture, Double?) {
            // The scene owns its encoding, not the resolve source. If it
            // replaced the attachment, the retained texture may be stale.
            guard let resolve, pass.colorAttachments[0].texture === color else { throw Failure.resolve }
            return try resolve(color, self)
        }
    }
}
