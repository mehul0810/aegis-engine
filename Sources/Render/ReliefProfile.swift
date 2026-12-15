import Metal

/// Orthographic height query for an extruded strip of eight metre-wide
/// segments. Each output float4 stores local hit X (-1 for a miss),
/// height-derived slope, directional ground shadow and horizontal motion
/// in metres. Caller owns output storage and chooses detail per strip.
public final class ReliefProfile {
    public enum Detail: Int { case normal, parallax, geometry }
    private let pass: SurfaceGridKernel
    private let heights: [Float]

    public init(queue: any MTLCommandQueue, width: Int, height: Int, heights: [Float]) throws {
        guard heights.count == 9, heights.allSatisfy({ (0...0.5).contains($0) }) else {
            throw RenderError.resources
        }
        pass = try SurfaceGridKernel(queue, width, height, "ReliefProfile")
        self.heights = heights
    }

    /// projectedX = x + shear * height. The shear bound prevents foldover.
    public func encode(detail: Detail, left: Float, metersPerPixel: Float,
                       shear: Float, previousShear: Float, output: any MTLBuffer,
                       command: any MTLCommandBuffer) -> Bool {
        guard abs(left) <= 64, (0.001...1).contains(metersPerPixel), abs(shear) <= 1, abs(previousShear) <= 1
        else { return false }
        let h = heights
        return pass.encode(command, output, nil, [
            [Float(pass.width), left, metersPerPixel, Float(detail.rawValue)],
            [shear, previousShear, 0, 0], [h[0], h[1], h[2], h[3]],
            [h[4], h[5], h[6], h[7]], [h[8], 0, 0, 0]
        ])
    }
}
