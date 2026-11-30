import Metal

/// Checked Metal bindings for the serial offscreen street plan. The caller must retain
/// this value and wait for GPU completion before reading or reusing its storage.
package struct StreetOffscreenBindings {
    package enum ValidationError: Error, Equatable {
        case invalidTexture(StreetOffscreenPass.Resource)
        case invalidReadbackBuffer
        case hdrBindingMismatch
    }

    private let plan: OffscreenFramePlan
    package let output: any MTLTexture
    private let depth: any MTLTexture
    package let radiance: (any MTLTexture)?
    package let readback: any MTLBuffer

    package init(plan: OffscreenFramePlan, device: any MTLDevice, output: any MTLTexture,
                 depth: any MTLTexture, radiance: (any MTLTexture)?, readback: any MTLBuffer) throws {
        func valid(_ texture: any MTLTexture, format: MTLPixelFormat, usage: MTLTextureUsage) -> Bool {
            texture.device === device && texture.pixelFormat == format && texture.usage.contains(usage)
                && texture.textureType == .type2D && texture.sampleCount == 1 && texture.mipmapLevelCount == 1
                && texture.width == plan.width && texture.height == plan.height
                && texture.storageMode == .private && !texture.isFramebufferOnly
                && texture.parent == nil && texture.buffer == nil && texture.heap == nil
        }

        guard (radiance != nil) == plan.hdr else { throw ValidationError.hdrBindingMismatch }
        guard valid(output, format: ToneMapPass.outputFormat, usage: .renderTarget) else {
            throw ValidationError.invalidTexture(.output)
        }
        guard valid(depth, format: StreetRenderer.depthFormat, usage: .renderTarget) else {
            throw ValidationError.invalidTexture(.depth)
        }
        if let radiance, !valid(radiance, format: ToneMapPass.sceneFormat, usage: [.renderTarget, .shaderRead]) {
            throw ValidationError.invalidTexture(.hdrScene)
        }
        guard readback.device === device, readback.storageMode == .shared, readback.heap == nil,
              readback.length == plan.readbackBytes else { throw ValidationError.invalidReadbackBuffer }

        self.plan = plan
        self.output = output
        self.depth = depth
        self.radiance = radiance
        self.readback = readback
    }

    package static func allocate(plan: OffscreenFramePlan, device: any MTLDevice) throws -> Self {
        func makeTexture(_ format: MTLPixelFormat, usage: MTLTextureUsage) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: plan.width,
                                                                       height: plan.height, mipmapped: false)
            descriptor.usage = usage
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }
            return texture
        }
        let output = try makeTexture(ToneMapPass.outputFormat, usage: .renderTarget)
        let depth = try makeTexture(StreetRenderer.depthFormat, usage: .renderTarget)
        let radiance = plan.hdr ? try makeTexture(ToneMapPass.sceneFormat, usage: [.renderTarget, .shaderRead]) : nil
        guard let readback = device.makeBuffer(length: plan.readbackBytes, options: .storageModeShared) else {
            throw RenderError.resources
        }
        return try Self(plan: plan, device: device, output: output, depth: depth, radiance: radiance, readback: readback)
    }

    package func makeScenePass() -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = radiance ?? output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    package func encodeReadback(_ command: any MTLCommandBuffer) throws {
        guard command.device === output.device, let blit = command.makeBlitCommandEncoder() else {
            throw RenderError.resources
        }
        blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: plan.width, height: plan.height, depth: 1),
                  to: readback, destinationOffset: 0, destinationBytesPerRow: plan.readbackStride,
                  destinationBytesPerImage: plan.readbackBytes)
        blit.endEncoding()
    }
}
