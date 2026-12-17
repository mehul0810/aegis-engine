import AegisCore
import AegisMetal
import Metal
import Darwin

/// A caller-owned destination. Never overlay history on the scheduled attachments.
struct RouteResolveOutput {
    let texture: any MTLTexture
    private let lease: ResourceResidencyLease

    init(targets: SceneSnapshotRenderTargetSet, ledger: ResourceResidencyBudget,
         phase: ResourceResidencyPhase = .inFlightRetirement) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: targets.colorPixelFormat, width: targets.width, height: targets.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let bytes = targets.width * targets.height * 4
        // Standalone textures may round the heap requirement up to the next VM page.
        let heap = targets.device.heapTextureSizeAndAlign(descriptor: descriptor).size
        let page = Int(getpagesize())
        guard targets.colorPixelFormat == .bgra8Unorm_srgb, heap > 0, heap <= Int.max - page
        else { throw RenderError.resources }
        let estimate = max(bytes, ((heap + page - 1) / page) * page)
        guard let charge = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: estimate)
        else { throw RenderError.resources }
        lease = try ledger.admit(charge, to: phase)
        guard let output = targets.device.makeTexture(descriptor: descriptor), output.allocatedSize <= estimate
        else { throw RenderError.badCommand("Resolve texture allocation exceeded its reservation") }
        texture = output
    }
}
