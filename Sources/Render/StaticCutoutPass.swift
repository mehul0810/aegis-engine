import AegisCore
import Foundation
import Metal
import simd

/// Immutable single-material, unlit cutout. Encode into a single-sample
/// RGBA8 sRGB / depth32Float pass with forward depth cleared to 1.
/// The caller owns the encoder and restores draw state for subsequent passes.
public final class StaticCutoutPass {
    private let vertices, indices: any MTLBuffer
    private let image: any MTLTexture
    private let pipeline: any MTLRenderPipelineState
    private let depth: any MTLDepthStencilState
    private let count: Int
    private let material: SIMD4<Float>

    public init(device: any MTLDevice, mesh: SceneMesh, cutoff: Double, factor: Double) throws {
        guard device.hasUnifiedMemory, mesh.materials.count == 1, let base = mesh.baseColor,
              mesh.normalMap == nil, mesh.metallicRoughnessMap == nil,
              let levels = MaterialMipChain.makeCutout(width: base.width, height: base.height,
                  rgba: base.rgba, cutoff: cutoff, factor: factor),
              let url = try MetalShaderResources.require().url(forResource: "Cutout", withExtension: "metal",
                                          subdirectory: "Geometry") else { throw RenderError.resources }
        let shader = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = shader.makeFunction(name: "cutout_vertex")
        descriptor.fragmentFunction = shader.makeFunction(name: "cutout_color")
        descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm_srgb
        descriptor.depthAttachmentPixelFormat = .depth32Float
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .less
        state.isDepthWriteEnabled = true
        let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb,
            width: base.width, height: base.height, mipmapped: true)
        layout.usage = .shaderRead
        layout.storageMode = .shared
        let data = mesh.vertices.flatMap { [SIMD4<Float>($0.position, 1), SIMD4<Float>($0.uv.x, $0.uv.y, 0, 0)] }
        guard let texture = device.makeTexture(descriptor: layout),
              let depthState = device.makeDepthStencilState(descriptor: state),
              let points = device.makeBuffer(bytes: data, length: data.count * MemoryLayout<SIMD4<Float>>.stride),
              let elements = device.makeBuffer(bytes: mesh.indices, length: mesh.indices.count * 2),
              levels.count == texture.mipmapLevelCount else { throw RenderError.resources }
        for (lod, level) in levels.enumerated() {
            level.rgba.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height), mipmapLevel: lod,
                                withBytes: bytes.baseAddress!, bytesPerRow: level.width * 4)
            }
        }
        image = texture
        vertices = points
        indices = elements
        count = mesh.indices.count
        depth = depthState
        let threshold = MaterialMipChain.firstCoveredByte(cutoff: cutoff, factor: factor)
        material = SIMD4(mesh.linearColor, Float(threshold))
    }

    @discardableResult
    public func encode(_ encoder: any MTLRenderCommandEncoder, clipFromMesh matrix: simd_float4x4) -> Bool {
        guard encoder.device === pipeline.device,
              (0..<4).allSatisfy({ column in (0..<4).allSatisfy { matrix[column][$0].isFinite } })
        else { return false }
        var transform = matrix
        var parameters = material
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.setFragmentTexture(image, index: 0)
        encoder.setFragmentBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: count, indexType: .uint16,
                                      indexBuffer: indices, indexBufferOffset: 0)
        return true
    }
}
