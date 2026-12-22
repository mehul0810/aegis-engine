import Foundation
import Metal
import simd

public enum StreetMotionDiagnosticError: Error {
    case disabled, invalidSize, invalidConfiguration, resources, pending, alreadyCreated
}

/// Independent validation policies; neither certifies reusable temporal color.
public enum StreetStaticHistorySampling: Equatable, Sendable {
    case strictNearest
    case conservativeSubpixel
}

struct StreetMotionUniform {
    let previousViewProjection: simd_float4x4
    let viewportAndPair: SIMD4<Float>
}

struct StreetHistoryEyes {
    let current: SIMD4<Float>
    let previous: SIMD4<Float>

    init(current: SIMD4<Float>, previousViewProjection: simd_float4x4?) {
        self.current = current
        guard let matrix = previousViewProjection else { previous = .zero; return }
        let homogeneous = simd_inverse(matrix) * SIMD4<Float>(0, 0, 1, 0)
        guard homogeneous.x.isFinite, homogeneous.y.isFinite, homogeneous.z.isFinite, homogeneous.w.isFinite,
              abs(homogeneous.w) > 1e-8 else { previous = .zero; return }
        let point = SIMD3(homogeneous.x, homogeneous.y, homogeneous.z) / homogeneous.w
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { previous = .zero; return }
        previous = SIMD4(point, 1)
    }
}

/// Serial, opt-in validation only. The output is RGBA32Float in top-left pixel coordinates:
/// R/G = previous minus current pixel position; B = static projection available.
/// With `validateStaticHistory`, A marks a sampled previous depth/identity match;
/// otherwise A = 0. Strict nearest sampling remains the default. The separate
/// conservative subpixel option can still miss unsampled geometry; neither mode
/// certifies temporal color or presentation history.
/// Actors, decorative meshes, background and frames without a previous view write zero.
/// Matrices are unjittered on the public rendering path. The package-only offscreen
/// reference may shift them; its vectors include that shift and do not remove jitter.
/// Read the texture only after `finishPending()` succeeds and `completedFrame` is non-nil.
/// One render command at a time is allowed on the owning renderer while this object exists.
/// Submit successful encodes in order and call `finishPending()` on the render thread,
/// including for a frame encoded without the diagnostic; untracked frames reset history.
public final class StreetMotionDiagnostic {
    public private(set) var texture: any MTLTexture
    public private(set) var completedFrame: StreetMotionFrame?
    public let validateStaticHistory: Bool
    public let historySampling: StreetStaticHistorySampling
    public var width: Int { texture.width }
    public var height: Int { texture.height }
    public var hasPendingFrame: Bool { pending != nil }

    let owner: ObjectIdentifier
    let queue: any MTLCommandQueue
    let staticPipeline: any MTLRenderPipelineState
    let unsupportedPipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    private let device: any MTLDevice
    private var depth0: any MTLTexture
    private var depth1: (any MTLTexture)?
    private var identity0: (any MTLTexture)?
    private var identity1: (any MTLTexture)?
    private var writeSlot = 0
    var depth: any MTLTexture { writeSlot == 0 ? depth0 : depth1! }
    var currentIdentity: (any MTLTexture)? { writeSlot == 0 ? identity0 : identity1 }
    var previousIdentity: (any MTLTexture)? { writeSlot == 0 ? identity1 : identity0 }
    var previousDepth: (any MTLTexture)? { validateStaticHistory ? (writeSlot == 0 ? depth1 : depth0) : nil }
    /// Treat as read-only; valid only after completion and before the next submission or invalidation.
    public var completedIdentityTexture: (any MTLTexture)? {
        guard completedFrame != nil, validateStaticHistory else { return nil }
        return writeSlot == 0 ? identity1 : identity0
    }
    /// Treat as read-only; nil for motion-only probes or without a completed frame.
    public var completedDepthTexture: (any MTLTexture)? {
        guard completedFrame != nil, validateStaticHistory else { return nil }
        return writeSlot == 0 ? depth1 : depth0
    }
    private var history = StreetMotionHistory()
    private var revision: UInt64 = 0
    private struct Pending {
        let command: any MTLCommandBuffer
        let frame: StreetMotionFrame?
        let cameraEpoch: UInt64
        let revision: UInt64
    }
    private var pending: Pending?

    init(owner: ObjectIdentifier, device: any MTLDevice, queue: any MTLCommandQueue,
         width: Int, height: Int, validateStaticHistory: Bool, historySampling: StreetStaticHistorySampling) throws {
        guard validateStaticHistory || historySampling == .strictNearest else { throw StreetMotionDiagnosticError.invalidConfiguration }
        guard StreetMotionHistory.supports(width: width, height: height, validateStaticHistory: validateStaticHistory)
        else { throw StreetMotionDiagnosticError.invalidSize }
        self.owner = owner; self.device = device; self.queue = queue
        self.validateStaticHistory = validateStaticHistory
        self.historySampling = historySampling
        guard let url = try MetalShaderResources.require().url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry")
        else { throw StreetMotionDiagnosticError.resources }
        let source = try String(contentsOf: url, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        let subpixel = validateStaticHistory && historySampling == .conservativeSubpixel
        let vertexName = validateStaticHistory ? (subpixel ? "street_history_subpixel_vertex" : "street_history_vertex") : "street_motion_vertex"
        let fragmentName = validateStaticHistory ? (subpixel ? "street_history_subpixel_static" : "street_history_static") : "street_motion_static"
        guard let vertex = library.makeFunction(name: vertexName),
              let staticFragment = library.makeFunction(name: fragmentName),
              let invalidFragment = library.makeFunction(name: validateStaticHistory ? "street_history_unsupported" : "street_motion_unsupported")
        else { throw StreetMotionDiagnosticError.resources }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = staticFragment
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        if validateStaticHistory { descriptor.colorAttachments[1].pixelFormat = .r16Uint }
        descriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        staticPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = invalidFragment
        unsupportedPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let state = device.makeDepthStencilState(descriptor: depthDescriptor) else { throw StreetMotionDiagnosticError.resources }
        depthState = state
        let targets = try Self.targets(device: device, width: width, height: height, validateStaticHistory: validateStaticHistory)
        texture = targets.output; depth0 = targets.depth0; depth1 = targets.depth1
        identity0 = targets.identity0; identity1 = targets.identity1
    }

    private struct Targets {
        let output: any MTLTexture
        let depth0: any MTLTexture
        let depth1: (any MTLTexture)?
        let identity0: (any MTLTexture)?
        let identity1: (any MTLTexture)?
    }

    private static func targets(device: any MTLDevice, width: Int, height: Int, validateStaticHistory: Bool) throws -> Targets {
        guard StreetMotionHistory.supports(width: width, height: height, validateStaticHistory: validateStaticHistory)
        else { throw StreetMotionDiagnosticError.invalidSize }
        let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        color.storageMode = .private; color.usage = [.renderTarget, .shaderRead]
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat, width: width, height: height, mipmapped: false)
        depth.storageMode = .private; depth.usage = validateStaticHistory ? [.renderTarget, .shaderRead] : .renderTarget
        if validateStaticHistory { depth.hazardTrackingMode = .tracked }
        guard let output = device.makeTexture(descriptor: color), let z = device.makeTexture(descriptor: depth)
        else { throw StreetMotionDiagnosticError.resources }
        guard validateStaticHistory else { return Targets(output: output, depth0: z, depth1: nil, identity0: nil, identity1: nil) }
        let identity = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: width, height: height, mipmapped: false)
        identity.storageMode = .private; identity.usage = [.renderTarget, .shaderRead]; identity.hazardTrackingMode = .tracked
        guard let otherDepth = device.makeTexture(descriptor: depth), let firstID = device.makeTexture(descriptor: identity),
              let secondID = device.makeTexture(descriptor: identity) else { throw StreetMotionDiagnosticError.resources }
        return Targets(output: output, depth0: z, depth1: otherDepth, identity0: firstID, identity1: secondID)
    }

    /// Changing dimensions invalidates history; a pending frame must be completed first.
    public func resize(width: Int, height: Int) throws {
        guard pending == nil else { throw StreetMotionDiagnosticError.pending }
        guard StreetMotionHistory.supports(width: width, height: height, validateStaticHistory: validateStaticHistory) else {
            invalidate(.invalidInput); throw StreetMotionDiagnosticError.invalidSize
        }
        guard width != self.width || height != self.height else { return }
        invalidate(.resize)
        let targets = try Self.targets(device: device, width: width, height: height, validateStaticHistory: validateStaticHistory)
        texture = targets.output; depth0 = targets.depth0; depth1 = targets.depth1
        identity0 = targets.identity0; identity1 = targets.identity1; writeSlot = 0
    }

    /// Call for a discontinuous camera change. A pending frame cannot restore old history.
    public func cameraCut() { invalidate(.cameraCut) }

    func invalidate(_ reason: StreetMotionResetReason) {
        history.invalidate(reason)
        revision &+= 1
        completedFrame = nil
    }

    func prepare(matrix: simd_float4x4, cameraEpoch: UInt64, driving: Bool) -> StreetMotionFrame? {
        guard pending == nil else { return nil }
        return history.prepare(matrix: matrix, width: width, height: height, cameraEpoch: cameraEpoch, driving: driving,
                               validateStaticHistory: validateStaticHistory)
    }

    func register(_ command: any MTLCommandBuffer, frame: StreetMotionFrame, cameraEpoch: UInt64) {
        completedFrame = nil
        pending = Pending(command: command, frame: frame, cameraEpoch: cameraEpoch, revision: revision)
    }

    func registerUntracked(_ command: any MTLCommandBuffer, cameraEpoch: UInt64) {
        invalidate(.skippedFrame)
        pending = Pending(command: command, frame: nil, cameraEpoch: cameraEpoch, revision: revision)
    }

    /// Returns false while the command is unfinished, failed or invalidated. On success,
    /// `completedFrame` is non-nil only for a diagnostic frame, not an untracked frame.
    @discardableResult
    public func finishPending() -> Bool {
        guard let pending else { return false }
        switch pending.command.status {
        case .completed:
            self.pending = nil
            guard pending.revision == revision else { return false }
            if let frame = pending.frame {
                history.complete(frame, cameraEpoch: pending.cameraEpoch)
                completedFrame = frame
                if validateStaticHistory { writeSlot = 1 - writeSlot }
            }
            return true
        case .error:
            self.pending = nil
            invalidate(.submissionFailed)
            return false
        default:
            return false
        }
    }
}
