import Foundation
import Metal
import simd

public enum StreetMotionDiagnosticError: Error {
    case disabled, invalidSize, resources, pending, alreadyCreated
}

struct StreetMotionUniform {
    let previousViewProjection: simd_float4x4
    let viewportAndPair: SIMD4<Float>
}

/// Serial, opt-in validation only. The output is RGBA32Float in top-left pixel coordinates:
/// R/G = previous minus current pixel position; B = static projection available; A = 0.
/// B does not validate previous depth, visibility, material history or temporal reuse.
/// Actors, decorative meshes, background and frames without a previous view write zero.
/// Matrices are unjittered; this type does not accept or remove jitter.
/// Read the texture only after `finishPending()` succeeds and `completedFrame` is non-nil.
/// One render command at a time is allowed on the owning renderer while this object exists.
/// Submit successful encodes in order and call `finishPending()` on the render thread,
/// including for a frame encoded without the diagnostic; untracked frames reset history.
public final class StreetMotionDiagnostic {
    public private(set) var texture: any MTLTexture
    public private(set) var completedFrame: StreetMotionFrame?
    public var width: Int { texture.width }
    public var height: Int { texture.height }
    public var hasPendingFrame: Bool { pending != nil }

    let owner: ObjectIdentifier
    let queue: any MTLCommandQueue
    let staticPipeline: any MTLRenderPipelineState
    let unsupportedPipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    private let device: any MTLDevice
    private(set) var depth: any MTLTexture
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
         width: Int, height: Int) throws {
        guard StreetMotionHistory.supports(width: width, height: height) else { throw StreetMotionDiagnosticError.invalidSize }
        self.owner = owner; self.device = device; self.queue = queue
        guard let url = Bundle.module.url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry")
        else { throw StreetMotionDiagnosticError.resources }
        let source = try String(contentsOf: url, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        guard let vertex = library.makeFunction(name: "street_motion_vertex"),
              let staticFragment = library.makeFunction(name: "street_motion_static"),
              let invalidFragment = library.makeFunction(name: "street_motion_unsupported")
        else { throw StreetMotionDiagnosticError.resources }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = staticFragment
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        descriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        staticPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = invalidFragment
        unsupportedPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let state = device.makeDepthStencilState(descriptor: depthDescriptor) else { throw StreetMotionDiagnosticError.resources }
        depthState = state
        let targets = try Self.targets(device: device, width: width, height: height)
        texture = targets.0; depth = targets.1
    }

    private static func targets(device: any MTLDevice, width: Int, height: Int) throws -> (any MTLTexture, any MTLTexture) {
        guard StreetMotionHistory.supports(width: width, height: height) else { throw StreetMotionDiagnosticError.invalidSize }
        let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        color.storageMode = .private; color.usage = [.renderTarget, .shaderRead]
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat, width: width, height: height, mipmapped: false)
        depth.storageMode = .private; depth.usage = .renderTarget
        guard let output = device.makeTexture(descriptor: color), let z = device.makeTexture(descriptor: depth)
        else { throw StreetMotionDiagnosticError.resources }
        return (output, z)
    }

    /// Changing dimensions invalidates history; a pending frame must be completed first.
    public func resize(width: Int, height: Int) throws {
        guard pending == nil else { throw StreetMotionDiagnosticError.pending }
        guard StreetMotionHistory.supports(width: width, height: height) else {
            invalidate(.invalidInput); throw StreetMotionDiagnosticError.invalidSize
        }
        guard width != self.width || height != self.height else { return }
        invalidate(.resize)
        let targets = try Self.targets(device: device, width: width, height: height)
        texture = targets.0; depth = targets.1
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
        return history.prepare(matrix: matrix, width: width, height: height, cameraEpoch: cameraEpoch, driving: driving)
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
