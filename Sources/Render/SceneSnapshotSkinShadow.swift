import AegisCore
import Metal
import simd

/// A single light-space window for an opaque, posed mesh. The center follows
/// the instance origin with a world-axis offset in metres. Outside the window
/// there is no additional shadow. Standard PBR receivers, complexion
/// surfaces and fitted portrait eyes and fibers can receive the shadow.
public struct SceneSnapshotSkinShadow: Equatable, Sendable {
    public static let resolution = 512
    public static let logicalTextureBytes = resolution * resolution * 4
    public let radiusMeters: Float
    public let centerOffsetMeters: SIMD3<Float>

    /// Coverage is ±radius across the light and ±2 radii along it.
    public init?(radiusMeters: Float, centerOffsetMeters: SIMD3<Float> = .zero) {
        guard (1...8).contains(radiusMeters),
              centerOffsetMeters.indices.allSatisfy({ abs(centerOffsetMeters[$0]) <= radiusMeters }) else { return nil }
        self.radiusMeters = radiusMeters
        self.centerOffsetMeters = centerOffsetMeters
    }
}

/// The skin generation already excludes overlapping pose submissions. The
/// shadow producer and its readers belong to that same command buffer.
struct SceneSnapshotSkinShadowPass {
    private let coverage: SceneSnapshotSkinShadow
    private let texture: any MTLTexture
    private let pipeline: any MTLRenderPipelineState
    private let fiberPipeline: (any MTLRenderPipelineState)?

    init(device: any MTLDevice, library: any MTLLibrary, coverage: SceneSnapshotSkinShadow,
         hasFibers: Bool = false) throws {
        let size = SceneSnapshotSkinShadow.resolution
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
            width: size, height: size, mipmapped: false)
        depth.usage = [.shaderRead, .renderTarget]
        depth.storageMode = .private
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.depthAttachmentPixelFormat = .depth32Float
        descriptor.vertexFunction = library.makeFunction(name: "street_snapshot_vertex")
        guard descriptor.vertexFunction != nil,
              let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let texture = device.makeTexture(descriptor: depth) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        self.coverage = coverage
        self.pipeline = pipeline
        if hasFibers {
            guard let fragment = library.makeFunction(name: "portrait_fiber_depth") else {
                throw SceneSnapshotRendererError.resourceAllocation
            }
            descriptor.fragmentFunction = fragment
            fiberPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } else {
            fiberPipeline = nil
        }
        self.texture = texture
    }

    struct Receiver {
        let projection: simd_float4x4
        let parameters: SIMD4<Float>
        let texture: any MTLTexture

        func bind(to encoder: any MTLRenderCommandEncoder) {
            var matrix = projection, values = parameters
            encoder.setFragmentBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 3)
            encoder.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
            encoder.setFragmentTexture(texture, index: 3)
        }
    }

    struct Caster {
        let vertices, indices: any MTLBuffer
        let indexCount: Int
        let fiberMask: (any MTLTexture)?
    }

    func encode(command: any MTLCommandBuffer, depthState: any MTLDepthStencilState,
                camera: SceneSnapshotCameraUniform, light: SceneRenderDirectionalLight,
                instance: SceneSnapshotInstanceUniform, casters: [Caster]) throws -> Receiver {
        let axis = light.directionTowardLight
        let up: SIMD3<Float> = abs(axis.y) < 0.99 ? [0,1,0] : [0,0,1]
        let right = simd_normalize(simd_cross(up, axis))
        let vertical = simd_cross(axis, right)
        let radius = coverage.radiusMeters
        let center = SIMD3(instance.origin.x, instance.origin.y, instance.origin.z) + coverage.centerOffsetMeters
        let texel = 2 * radius / Float(SceneSnapshotSkinShadow.resolution)
        // Keep a stationary receiver on the same texel grid as the actor moves.
        func snap(_ v: SIMD3<Float>) -> Float { (simd_dot(center, v) / texel).rounded() * texel }
        let inverseDepth: Float = 1 / (4 * radius)
        let projection = simd_float4x4(rows: [
            SIMD4(right, -snap(right)) / radius,
            SIMD4(vertical, -snap(vertical)) / radius,
            SIMD4(-axis, simd_dot(center, axis) + 2 * radius) * inverseDepth,
            SIMD4(0,0,0,1)
        ])
        guard projection.columns.3.indices.allSatisfy({ projection.columns.3[$0].isFinite }) else {
            throw SceneSnapshotRendererError.invalidView
        }
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = texture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw SceneSnapshotRendererError.resourceAllocation
        }
        defer { encoder.endEncoding() }
        encoder.label = "Snapshot posed directional caster"
        encoder.setDepthStencilState(depthState)
        var pose = instance, view = camera
        view.viewProjection = projection
        var tint = SIMD4<Float>(repeating: 1)
        encoder.setVertexBytes(&pose, length: MemoryLayout<SceneSnapshotInstanceUniform>.stride, index: 1)
        encoder.setVertexBytes(&view, length: MemoryLayout<SceneSnapshotCameraUniform>.stride, index: 2)
        encoder.setVertexBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
        for caster in casters {
            if let mask = caster.fiberMask {
                guard let fiberPipeline else { throw SceneSnapshotRendererError.invalidBudget }
                encoder.setRenderPipelineState(fiberPipeline)
                encoder.setFragmentTexture(mask, index: 0)
            } else {
                encoder.setRenderPipelineState(pipeline)
            }
            encoder.setVertexBuffer(caster.vertices, offset: 0, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: caster.indexCount, indexType: .uint16,
                                          indexBuffer: caster.indices, indexBufferOffset: 0)
        }
        return Receiver(projection: projection,
            parameters: [0.002 * inverseDepth, inverseDepth, texel, 1 / Float(texture.width)], texture: texture)
    }
}
