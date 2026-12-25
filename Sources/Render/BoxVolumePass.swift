import AegisCore
import Foundation
import Metal
import simd

/// One analytic homogeneous box. Each pixel reads three float4 records:
/// unit ray direction and opaque distance, linear opaque RGB and pane
/// distance, straight linear pane RGB and opacity. Distances are in metres.
/// The caller owns valid finite input records and a disjoint float4 output.
public final class BoxVolumePass {
    private let pass: SurfaceGridKernel

    public init(queue: any MTLCommandQueue, width: Int, height: Int) throws {
        pass = try SurfaceGridKernel(queue, width, height, .boxVolume)
    }

    /// Under pressure set enabled to false to composite without fog.
    @discardableResult
    public func encode(camera: SIMD3<Float>, minimum: SIMD3<Float>, maximum: SIMD3<Float>,
                       atmosphere: SceneAtmosphere, enabled: Bool,
                       rays: any MTLBuffer, output: any MTLBuffer,
                       command: any MTLCommandBuffer) -> Bool {
        guard (0..<3).allSatisfy({ abs(camera[$0]) <= 65536 && abs(minimum[$0]) <= 65536 &&
            abs(maximum[$0]) <= 65536 && minimum[$0] < maximum[$0] }) else { return false }
        return pass.encode(command, output, rays, [
            SIMD4(camera, Float(pass.width)), SIMD4(minimum, 0), SIMD4(maximum, 0),
            SIMD4(atmosphere.linearHazeColor, enabled ? atmosphere.extinctionPerMeter : 0)
        ])
    }
}

final class SurfaceGridKernel {
    let width: Int
    private let count: Int
    private let grid: SerialComputeGrid
    private let pipeline: any MTLComputePipelineState

    init(_ queue: any MTLCommandQueue, _ width: Int, _ height: Int, _ name: MetalShaderResources.Source) throws {
        guard let grid = SerialComputeGrid(queue: queue, width: width, height: height) else { throw RenderError.resources }
        let library = try queue.device.makeLibrary(source: name.load(), options: nil)
        guard let function = library.makeFunction(name: name.rawValue) else { throw RenderError.resources }
        pipeline = try queue.device.makeComputePipelineState(function: function)
        self.grid = grid
        self.width = width
        count = width * height
    }

    func encode(_ command: any MTLCommandBuffer, _ output: any MTLBuffer, _ input: (any MTLBuffer)?,
                _ vectors: [SIMD4<Float>]) -> Bool {
        guard (1...5).contains(vectors.count) else { return false }
        var buffers: [SerialComputeGrid.BufferBinding] = [
            .init(output, index: 0, minimumBytes: count * 16, access: .write)
        ]
        if let input { buffers.append(.init(input, index: 2, minimumBytes: count * 48, access: .read)) }
        let bytes = vectors.withUnsafeBytes { Array($0) }
        return grid.encode(command: command, pipeline: pipeline,
            group: MTLSize(width: 8, height: 8, depth: 1), buffers: buffers,
            constants: [.init(index: 1, bytes: bytes)]) != nil
    }
}
