import Foundation
import Metal
import simd

/// Offscreen projection diagnostic. R/G are previous minus current pixels in
/// top-left coordinates. B marks an in-viewport previous projection. A is zero.
package final class RegisteredMeshMotionDiagnostic {
    package struct Frame {
        let owner: RegisteredMeshVersion
        let poses: BoxSceneSnapshot.RegisteredMeshFrame
        let viewProjection: simd_float4x4
    }

    let owner = RegisteredMeshVersion()
    let pipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    package let texture: any MTLTexture

    /// Reuses current scene depth. This allocates exactly one logical 16-byte/pixel
    /// target; use one retaining command at a time and wait before reading or reusing it.
    package init(device: any MTLDevice, width: Int, height: Int) throws {
        guard (1...4096).contains(width), (1...2160).contains(height),
              width * height * 16 <= 128 * 1024 * 1024 else { throw StreetMotionDiagnosticError.invalidSize }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let compare = MTLDepthStencilDescriptor()
        compare.depthCompareFunction = .equal
        compare.isDepthWriteEnabled = false
        guard let url = Bundle.module.url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry"),
              let texture = device.makeTexture(descriptor: descriptor),
              let state = device.makeDepthStencilState(descriptor: compare) else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "street_registered_motion_vertex")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "street_motion_static")
        pipelineDescriptor.colorAttachments[0].pixelFormat = descriptor.pixelFormat
        pipelineDescriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        self.texture = texture
        depthState = state
    }
}
