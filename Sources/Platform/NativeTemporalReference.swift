import AegisMetal
import Metal
import simd

/// Opt-in native lab path for explicit rigid scenes. All commands use one queue.
final class NativeTemporalReference {
    static func bytesPerPixel(encoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding) -> Int {
        8 + MixedTemporalResolve.bytesPerPixel + encoding.logicalBytesPerPixel
    }
    private static let shifts: [SIMD2<Float>] = [[-0.25, -0.25], [0.25, 0.25], [-0.25, 0.25], [0.25, -0.25]]

    let width: Int
    let height: Int
    let encoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding
    var logicalBytes: Int { width * height * Self.bytesPerPixel(encoding: encoding) }
    private let diagnostic: RegisteredMeshMotionDiagnostic
    private let resolve: MixedTemporalResolve
    private let raw: [any MTLTexture]
    private var previous: RegisteredMeshMotionDiagnostic.Frame?
    private var slot = 0
    private var phase = 0

    var hasPendingCommands: Bool { diagnostic.hasPendingCommands }
    var contribution: any MTLTexture { resolve.contribution }
    private(set) var usedPreviousFrame = false

    static func supports(width: Int, height: Int, recommendedBytes: UInt64,
                         encoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding = .packed) -> Bool {
        guard (1...3840).contains(width), (1...2160).contains(height) else { return false }
        let bytes = width * height * bytesPerPixel(encoding: encoding)
        return bytes <= 512 * 1024 * 1024 && (recommendedBytes == 0 || UInt64(bytes) <= recommendedBytes / 8)
    }

    init(device: any MTLDevice, width: Int, height: Int, encoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding) throws {
        guard Self.supports(width: width, height: height, recommendedBytes: device.recommendedMaxWorkingSetSize,
                            encoding: encoding)
        else { throw RenderError.resources }
        self.width = width
        self.height = height
        self.encoding = encoding
        diagnostic = try RegisteredMeshMotionDiagnostic(device: device, width: width, height: height,
                                                        encoding: encoding, includeStaticProjections: true,
                                                        validateStaticHistory: true, staticHistorySampling: .conservativeSubpixel,
                                                        framesInFlight: 2)
        resolve = try MixedTemporalResolve(device: device, width: width, height: height, policy: .rotate)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                     width: width, height: height, mipmapped: false)
        description.storageMode = .private
        description.hazardTrackingMode = .tracked
        description.usage = [.renderTarget, .shaderRead]
        guard let primary = device.makeTexture(descriptor: description) else { throw RenderError.resources }
        raw = [primary, resolve.spareRaw]
    }

    func reset() {
        previous = nil
        usedPreviousFrame = false
        phase = 0
    }

    func abandon(_ command: any MTLCommandBuffer) {
        diagnostic.abandonUnsubmitted(command)
        reset()
    }

    func encode(renderer: StreetRenderer, snapshot: BoxSceneSnapshot, pass: MTLRenderPassDescriptor,
                command: any MTLCommandBuffer) throws -> (any MTLTexture)? {
        guard let scene = pass.copy() as? MTLRenderPassDescriptor else { return nil }
        let color = raw[slot]
        if !diagnostic.canReuse(previous) { reset() }
        let shift = Self.shifts[phase]
        scene.colorAttachments[0].texture = color
        scene.depthAttachment.storeAction = .store
        guard let receipt = renderer.encodeRegisteredMeshMotion(snapshot: snapshot, pass: scene, command: command,
                                                                 diagnostic: diagnostic, previous: previous,
                                                                 rasterShiftPixels: shift) else { return nil }
        try resolve.encodeColor(current: color, history: raw[1 - slot], motion: diagnostic.texture, shift: shift,
                                useHistory: receipt.hasPreviousFrame, command: command)
        previous = receipt
        usedPreviousFrame = receipt.hasPreviousFrame
        slot = 1 - slot
        phase = (phase + 1) % Self.shifts.count
        return resolve.output
    }
}
