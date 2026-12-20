import AegisCore
import Metal

/// One depth-tested, read-only draw after opaque geometry in the same encoder.
struct SceneRainPipeline {
    let pipeline: any MTLRenderPipelineState
    let depth: any MTLDepthStencilState

    init(device: any MTLDevice, library: any MTLLibrary, format: MTLPixelFormat, glazing: Bool = false) throws {
        guard let vertex = library.makeFunction(name: glazing ? "street_glass_vertex" : "street_rain_vertex"),
              let fragment = library.makeFunction(name: glazing ? "street_glass_fragment" : "street_rain_fragment") else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.depthAttachmentPixelFormat = RenderTargetCompatibility.depthFormat
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = format
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = glazing ? .one : .sourceAlpha
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.writeMask = [.red, .green, .blue]
        let test = MTLDepthStencilDescriptor()
        test.depthCompareFunction = .less
        test.isDepthWriteEnabled = false
        guard let depth = device.makeDepthStencilState(descriptor: test),
              let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        self.depth = depth
        self.pipeline = pipeline
    }

    struct Draw {
        let pipeline: SceneRainPipeline
        let count: Int
        let minimumPhase: SIMD4<Float>
        let extentIntensity: SIMD4<Float>
        let viewport: SIMD2<Float>
        let driftMeters: SIMD2<Float>

        func encode(_ encoder: any MTLRenderCommandEncoder) {
            encoder.setRenderPipelineState(pipeline.pipeline)
            encoder.setDepthStencilState(pipeline.depth)
            var uniforms = (minimumPhase, extentIntensity, SIMD4(viewport.x, viewport.y, driftMeters.x, driftMeters.y))
            withUnsafeBytes(of: &uniforms) {
                encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
        }
    }
}
