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
    let coverage: any MTLTexture
    let coveragePipeline: any MTLRenderPipelineState
    let tangentCoveragePipeline: any MTLRenderPipelineState
    let depthState: any MTLDepthStencilState
    package let texture: any MTLTexture

    /// Reuses scene depth and allocates 18 logical bytes/pixel for motion and coverage.
    /// Use one retaining command at a time and wait before reading or reusing it.
    package init(device: any MTLDevice, width: Int, height: Int) throws {
        guard (1...4096).contains(width), (1...2160).contains(height),
              width * height * 18 <= 160 * 1024 * 1024 else { throw StreetMotionDiagnosticError.invalidSize }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        let coverageDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
                                                                          width: width, height: height, mipmapped: false)
        coverageDescriptor.storageMode = .private
        coverageDescriptor.usage = [.renderTarget, .shaderRead]
        let compare = MTLDepthStencilDescriptor()
        compare.depthCompareFunction = .equal
        compare.isDepthWriteEnabled = false
        guard let url = Bundle.module.url(forResource: "StreetMotion", withExtension: "metal", subdirectory: "Geometry"),
              let geometryURL = Bundle.module.url(forResource: "Street", withExtension: "metal", subdirectory: "Geometry"),
              let texture = device.makeTexture(descriptor: descriptor),
              let coverage = device.makeTexture(descriptor: coverageDescriptor),
              let state = device.makeDepthStencilState(descriptor: compare) else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "street_registered_motion_vertex")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "street_registered_motion")
        pipelineDescriptor.colorAttachments[0].pixelFormat = descriptor.pixelFormat
        pipelineDescriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        let geometryLibrary = try device.makeLibrary(source: String(contentsOf: geometryURL, encoding: .utf8), options: nil)
        let coveragePipelineDescriptor = MTLRenderPipelineDescriptor()
        coveragePipelineDescriptor.vertexFunction = geometryLibrary.makeFunction(name: "street_vertex")
        coveragePipelineDescriptor.fragmentFunction = library.makeFunction(name: "registered_mesh_coverage")
        coveragePipelineDescriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
        let attachment = coveragePipelineDescriptor.colorAttachments[0]!
        attachment.pixelFormat = .r16Float
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .one
        coveragePipeline = try device.makeRenderPipelineState(descriptor: coveragePipelineDescriptor)
        coveragePipelineDescriptor.vertexFunction = geometryLibrary.makeFunction(name: "street_vertex_tangent")
        tangentCoveragePipeline = try device.makeRenderPipelineState(descriptor: coveragePipelineDescriptor)
        self.coverage = coverage
        self.texture = texture
        depthState = state
    }
}
