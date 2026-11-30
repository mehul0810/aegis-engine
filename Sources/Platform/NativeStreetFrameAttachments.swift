import AegisMetal
import Metal

/// Validates the single-sample attachments supplied together by MetalKit. The drawable
/// determines the projection for this command. Use the validated descriptor inside the same draw callback.
package struct NativeStreetFrameAttachments {
    let pass: MTLRenderPassDescriptor
    let output: any MTLTexture
    let aspect: Float

    package init?(pass: MTLRenderPassDescriptor, drawableTexture: any MTLTexture, device: any MTLDevice) {
        guard let color = pass.colorAttachments[0], let depth = pass.depthAttachment,
              let depthTexture = depth.texture,
              color.texture === drawableTexture,
              drawableTexture.pixelFormat == .bgra8Unorm_srgb,
              depthTexture.pixelFormat == StreetRenderer.depthFormat,
              drawableTexture.device === device, depthTexture.device === device,
              drawableTexture.textureType == .type2D, depthTexture.textureType == .type2D,
              drawableTexture.sampleCount == 1, depthTexture.sampleCount == 1,
              color.level == 0, color.slice == 0, color.depthPlane == 0,
              depth.level == 0, depth.slice == 0, depth.depthPlane == 0,
              color.storeAction == .store,
              drawableTexture.width > 0, drawableTexture.height > 0,
              depthTexture.width == drawableTexture.width, depthTexture.height == drawableTexture.height,
              pass.renderTargetWidth == 0 || pass.renderTargetWidth == drawableTexture.width,
              pass.renderTargetHeight == 0 || pass.renderTargetHeight == drawableTexture.height else { return nil }
        self.pass = pass
        output = drawableTexture
        aspect = Float(drawableTexture.width) / Float(drawableTexture.height)
    }
}
