import Foundation
import AegisCore
import AegisMetal
import Metal
import MetalFX
import simd

/// Lock the camera and vary only the vertex weight before replaying the key boundary.
@MainActor
func verifyBoardingMotion(_ scene: VehicleTripScene, route: [VehicleTrip.State], transfer: Int) throws -> [(String, Data)] {
    let failure = InteractionSimulation.Failure.verificationFailed
    guard let device = MTLCreateSystemDefaultDevice(), MTLFXTemporalScalerDescriptor.supportsDevice(device)
    else { print("Temporal boarding skipped: MetalFX temporal unavailable"); return [] }
    let limits = try HomeScene.limits()
    let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: scene.meshes,
        budget: limits.rendererBudget, sharedBudget: limits.sharedBudget)
    let width = 640, height = 360
    let scaler = try HDRTemporalUpscalePass(device: device, inputWidth: width, inputHeight: height,
        outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
    func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
        let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        info.storageMode = .private
        info.usage = [.renderTarget, usage]
        guard let result = device.makeTexture(descriptor: info) else { throw failure }
        return result
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = try texture(.rgba16Float, [scaler.requiredInputUsage, .shaderRead])
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.depthAttachment.texture = try texture(.depth32Float, scaler.requiredDepthUsage)
    pass.depthAttachment.loadAction = .clear
    pass.depthAttachment.storeAction = .store
    pass.depthAttachment.clearDepth = 1
    let bytes = width * height * 4
    guard let buffer = device.makeBuffer(length: bytes + 256, options: .storageModeShared) else { throw failure }
    let start = transfer - CoupeBoarding.ticks + CoupeBoarding.approach + 48
    guard route.indices.contains(start), start + 5 < transfer else { throw failure }
    let comparison: BoardingReveal?
    do {
        comparison = try BoardingReveal(device: device)
    } catch HDRTemporalUpscalePass.Failure.unsupported {
        print("Boarding reveal unavailable")
        comparison = nil
    }
    var revealFiles = [(String, Data)]()
    if let comparison {
        guard let empty = scene.snapshot(route[start], aspect: Float(width)/Float(height), frame: 1,
            showWalker: false, showDriver: false, showGlass: false, inspectionYaw: 0.72,
            inspectionFocus: route[start].focus) else { throw failure }
        try comparison.captureEmptyScene(empty, renderer: renderer, view: SnapshotLabScene.viewID)
    }
    var counts = [Int]()
    func check(_ tick: UInt64, _ offset: Int, blend: Float? = nil, reset: Bool = false,
               hold: Bool = false, glass: Bool = false) throws {
        guard let snapshot = scene.snapshot(route[start + offset], aspect: Float(width)/Float(height), frame: tick,
            showGlass: glass, inspectionYaw: 0.72, inspectionBlend: blend, inspectionFocus: route[start].focus)
        else { throw failure }
        let frame = try renderer.beginFrame()
        let output = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
            pass: pass, frame: frame, scaler: scaler, cameraCutEpoch: tick < 7 ? 0 : 1)
        guard !glass, scaler.lastReset == reset else { throw failure }
        if tick == 2 { try comparison?.captureBaseline(output, frame: frame) }
        try copyBoardingDiagnostics(frame: frame, motion: scaler.motion, output: output, buffer: buffer)
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw failure }
        let center = SIMD4<Float>(buffer.contents().load(fromByteOffset: bytes, as: SIMD4<Float16>.self))
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite, max(center.x, center.y, center.z) > 0 else { throw failure }
        let motion = buffer.contents().assumingMemoryBound(to: SIMD2<Float16>.self)
        var moving = 0
        var peak: Float = 0
        for pixel in 0..<(width * height) {
            let speed = simd_length(SIMD2<Float>(motion[pixel]))
            guard speed.isFinite else { throw failure }
            if speed > 0.1 { moving += 1 }
            peak = max(peak, speed)
        }
        guard (reset || hold) ? peak <= 0.05 : moving >= 20 else {
            print("Temporal motion mismatch", tick, moving, peak)
            throw failure
        }
        counts.append(moving)
        if tick <= 3, let comparison {
            try comparison.compare(snapshot, renderer: renderer, input: pass, view: SnapshotLabScene.viewID)
            if tick == 2 { revealFiles = comparison.files() }
        }
    }
    try check(1, 0, blend: 0, reset: true)
    try check(2, 0, blend: 1)
    try check(3, 0, blend: 1, hold: true)
    try check(4, 0)
    try check(5, 1)
    try check(6, 2)
    try check(7, 3, reset: true)
    do {
        try check(8, 4, glass: true)
        throw failure
    } catch SceneSnapshotRendererError.invalidRenderTarget {}
    try check(8, 4, reset: true)
    try check(9, 5)
    print("Temporal boarding moving pixels", counts)
    if let comparison {
        func variant(glass: Bool) throws -> RenderSceneSnapshot {
            guard let snapshot = scene.snapshot(route[start + 4], aspect: Float(width)/Float(height), frame: 10,
                showGlass: glass, inspectionYaw: 0.72, inspectionFocus: route[start].focus) else { throw failure }
            return snapshot
        }
        scaler.invalidateHistory()
        let changed = try comparison.verifyNativeGlass(opaque: variant(glass: false), glass: variant(glass: true),
            renderer: renderer, view: SnapshotLabScene.viewID)
        // Retry the same logical frame without glass. No ID gap or cut forces a reset.
        try check(10, 4, reset: true)
        try check(11, 5)
        print("Native glass changed pixels", changed, "reentry moving pixels", counts[9], counts[10])
    }
    return revealFiles
}

/// Keep the synchronous Metal copies outside the nested main-actor replay closure.
private func copyBoardingDiagnostics(frame: SceneSnapshotFrame, motion: any MTLTexture,
                                     output: any MTLTexture, buffer: any MTLBuffer) throws {
    let width = motion.width, height = motion.height
    let bytes = width * height * 4
    try frame.withBlitCommandEncoder {
        $0.copy(from: motion, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                sourceSize: MTLSize(width: width, height: height, depth: 1), to: buffer,
                destinationOffset: 0, destinationBytesPerRow: width*4, destinationBytesPerImage: bytes)
        $0.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: width, y: height, z: 0),
                sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: buffer,
                destinationOffset: bytes, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
    }
}
