import Foundation
import Metal

/// Serial diagnostic meter. Successful encodes must be committed before reading.
package final class HDRLuminanceMeter {
    package struct Reading: Equatable {
        package let sampledPixels: Int
        package let validPixels: Int
        package let medianLuminance: Float?
    }

    package enum Sampling: Equatable {
        case centered, denseCentered, stratified

        fileprivate var gridLimit: Int { self == .centered ? 16 : 32 }
    }

    private let sampling: Sampling
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState
    private let samples: any MTLBuffer
    private var pending: (command: any MTLCommandBuffer, count: Int)?

    package init(queue: any MTLCommandQueue, sampling: Sampling = .centered) throws {
        let device = queue.device
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        guard let shader = try MetalShaderResources.require().url(forResource: "ToneMap", withExtension: "metal",
                                             subdirectory: "PostProcessing") else { throw RenderError.resources }
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: options)
        let byteCount = sampling.gridLimit * sampling.gridLimit * MemoryLayout<Float>.stride
        guard let function = library.makeFunction(name: "hdr_luminance_samples"),
              let samples = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            throw RenderError.resources
        }
        pipeline = try device.makeComputePipelineState(function: function)
        self.sampling = sampling
        self.samples = samples
        self.queue = queue
    }

    package func encode(source: any MTLTexture, command: any MTLCommandBuffer,
                        reducedWork: Bool = false) -> Bool {
        let gridLimit = reducedWork ? min(16, sampling.gridLimit) : sampling.gridLimit
        let dimensionLimit = Int(UInt32.max) / (8 * gridLimit)
        guard pending == nil, command.commandQueue === queue, command.status == .notEnqueued,
              command.retainedReferences, source.device === queue.device,
              source.pixelFormat == ToneMapPass.sceneFormat, source.textureType == .type2D,
              source.usage.contains(.shaderRead), source.sampleCount == 1,
              (1...dimensionLimit).contains(source.width), (1...dimensionLimit).contains(source.height),
              let encoder = command.makeComputeCommandEncoder() else { return false }
        let width = min(source.width, gridLimit)
        let height = min(source.height, gridLimit)
        let jitter = sampling == .stratified && source.width >= 128 && source.height >= 128
        var grid = SIMD4(UInt32(width), UInt32(height), jitter ? 1 : 0, 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(samples, offset: 0, index: 0)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD4<UInt32>>.size, index: 1)
        // Pack reduced rows into a SIMD group where the pipeline permits it.
        let lanes = min(pipeline.threadExecutionWidth, pipeline.maxTotalThreadsPerThreadgroup)
        let columns = min(width, lanes)
        let rows = reducedWork ? min(height, lanes / columns) : 1
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: columns, height: rows, depth: 1))
        encoder.endEncoding()
        pending = (command, width * height)
        return true
    }

    /// Releases an encoded reading when its owner will discard the uncommitted command.
    package func abandonUnsubmitted(_ command: any MTLCommandBuffer) -> Bool {
        guard pending?.command === command, command.status == .notEnqueued else { return false }
        pending = nil
        return true
    }

    /// Reads only completed GPU writes and consumes the pending result.
    package func takeReading() -> Reading? {
        guard let pending else { return nil }
        switch pending.command.status {
        case .error:
            self.pending = nil
            return nil
        case .completed:
            self.pending = nil
            let pointer = samples.contents().assumingMemoryBound(to: Float.self)
            let values = UnsafeBufferPointer(start: pointer, count: pending.count)
                .filter { $0.isFinite && $0 >= 0 }.sorted()
            let sufficient = values.count > pending.count / 2
            let midpoint = sufficient ? values[(values.count - 1) / 2] : nil
            let usable = midpoint.flatMap { $0 > 0 ? $0 : nil }
            return Reading(sampledPixels: pending.count, validPixels: values.count, medianLuminance: usable)
        default:
            return nil
        }
    }
}
