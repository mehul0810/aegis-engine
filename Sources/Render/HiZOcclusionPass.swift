import Foundation
import Metal

/// Builds a conservative MAX-depth `r32Float` hierarchical-Z (Hi-Z) mip pyramid
/// from a `depth32Float` buffer for GPU occlusion culling.
public final class HiZOcclusionPass {
    public let width: Int
    public let height: Int
    public let mipLevels: Int
    public let pyramidTexture: any MTLTexture

    public var logicalTextureBytes: Int {
        var total = 0
        for level in 0..<mipLevels {
            let w = max(1, width >> level)
            let h = max(1, height >> level)
            total += w * h * MemoryLayout<Float>.stride
        }
        return total
    }

    private let copyPipeline: any MTLComputePipelineState
    private let reducePipeline: any MTLComputePipelineState
    private let mipViews: [any MTLTexture]

    public init(device: any MTLDevice, width: Int, height: Int, maximumBytes: Int = 64 * 1_024 * 1_024) throws {
        guard (1...4_096).contains(width), (1...4_096).contains(height), maximumBytes > 0 else {
            throw ProductionFramePipeline.Failure.invalidDimensions
        }
        self.width = width
        self.height = height
        self.mipLevels = 1 + Int(floor(log2(Double(max(width, height)))))

        var totalBytes = 0
        for level in 0..<mipLevels {
            totalBytes += max(1, width >> level) * max(1, height >> level) * 4
        }
        guard totalBytes <= maximumBytes else {
            throw ProductionFramePipeline.Failure.budgetExceeded(required: totalBytes, limit: maximumBytes)
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: width, height: height, mipmapped: mipLevels > 1)
        desc.mipmapLevelCount = mipLevels
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw ProductionFramePipeline.Failure.resourceAllocation
        }
        texture.label = "AEGIS Hi-Z Depth Pyramid"
        pyramidTexture = texture

        var views: [any MTLTexture] = []
        views.reserveCapacity(mipLevels)
        for level in 0..<mipLevels {
            guard let view = texture.makeTextureView(pixelFormat: .r32Float, textureType: .type2D,
                                                     levels: level..<(level + 1), slices: 0..<1) else {
                throw ProductionFramePipeline.Failure.resourceAllocation
            }
            views.append(view)
        }
        mipViews = views

        let source = try MetalShaderResources.Source.hizPyramid.load()
        let library = try device.makeLibrary(source: source, options: nil)
        guard let copyFn = library.makeFunction(name: "aegis_hiz_copy_depth"),
              let reduceFn = library.makeFunction(name: "aegis_hiz_reduce_max") else {
            throw ProductionFramePipeline.Failure.shaderMissing("aegis_hiz_*")
        }
        copyPipeline = try device.makeComputePipelineState(function: copyFn)
        reducePipeline = try device.makeComputePipelineState(function: reduceFn)
    }

    @discardableResult
    public func encode(depthSource: any MTLTexture, command: any MTLCommandBuffer) -> Bool {
        guard command.status == .notEnqueued, command.retainedReferences,
              command.device === copyPipeline.device, depthSource.device === command.device,
              depthSource.textureType == .type2D, depthSource.sampleCount == 1,
              depthSource.usage.contains(.shaderRead), depthSource.storageMode != .memoryless,
              depthSource.hazardTrackingMode != .untracked,
              depthSource.pixelFormat == .depth32Float,
              depthSource.width == width, depthSource.height == height,
              let encoder = command.makeComputeCommandEncoder() else { return false }
        encoder.label = "AEGIS Hi-Z Build"

        func dispatch(_ pipeline: any MTLComputePipelineState, w: Int, h: Int) {
            let tw = min(max(pipeline.threadExecutionWidth, 1), max(w, 1))
            let th = min(max(pipeline.maxTotalThreadsPerThreadgroup / tw, 1), max(h, 1))
            encoder.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        }

        // Copy depth -> mip 0
        encoder.setComputePipelineState(copyPipeline)
        encoder.setTexture(depthSource, index: 0)
        encoder.setTexture(mipViews[0], index: 1)
        dispatch(copyPipeline, w: width, h: height)
        encoder.memoryBarrier(scope: .textures)

        // Reduce mip i-1 -> mip i
        if mipLevels > 1 {
            encoder.setComputePipelineState(reducePipeline)
            for level in 1..<mipLevels {
                let dstW = max(1, width >> level)
                let dstH = max(1, height >> level)
                encoder.setTexture(mipViews[level - 1], index: 0)
                encoder.setTexture(mipViews[level], index: 1)
                dispatch(reducePipeline, w: dstW, h: dstH)
                encoder.memoryBarrier(scope: .textures)
            }
        }
        encoder.endEncoding()
        return true
    }
}
