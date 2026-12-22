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
        pass = try SurfaceGridKernel(queue, width, height, "BoxVolume")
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

    init(_ queue: any MTLCommandQueue, _ width: Int, _ height: Int, _ name: String) throws {
        guard let grid = SerialComputeGrid(queue: queue, width: width, height: height),
              let url = try MetalShaderResources.require().url(forResource: name, withExtension: "metal", subdirectory: "Geometry")
        else { throw RenderError.resources }
        let library = try queue.device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let function = library.makeFunction(name: name) else { throw RenderError.resources }
        pipeline = try queue.device.makeComputePipelineState(function: function)
        self.grid = grid
        self.width = width
        count = width * height
    }

    func encode(_ command: any MTLCommandBuffer, _ output: any MTLBuffer, _ input: (any MTLBuffer)?,
                _ vectors: [SIMD4<Float>]) -> Bool {
        guard grid.accepts(command), output.device === pipeline.device, output.length >= count * 16 else { return false }
        if let input {
            guard input !== output, input.device === pipeline.device, input.length >= count * 48 else { return false }
        }
        guard let encoder = command.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(output, offset: 0, index: 0)
        vectors.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
        if let input { encoder.setBuffer(input, offset: 0, index: 2) }
        grid.dispatch(encoder, group: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        return true
    }
}
