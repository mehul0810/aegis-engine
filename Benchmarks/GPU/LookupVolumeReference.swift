import AegisCore
import AegisMetal
import Foundation
import Metal

/// Original lab scene. The GPU generates the wall and pane records directly
/// from the just-written lighting map. No readback between these three passes.
struct LookupVolumeReference {
    static let width = 128
    static let height = 64
    static let count = width * height
    static let haze = SIMD3<Float>(0.1875, 0.25, 0.375)
    static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void illuminate(texture2d<half, access::write> light [[texture(0)]],
                               constant float4 &base [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
            float4 offset = float4(p.x % 32, p.y % 16, (p.x + p.y) % 8, 0) / 16;
            light.write(half4(base + offset), p);
        }

        kernel void tracePane(texture2d<half, access::read> light [[texture(0)]],
                              device float4 *rays [[buffer(0)]], constant uint &frame [[buffer(1)]],
                              uint2 p [[thread_position_in_grid]]) {
            uint i = (p.y * light.get_width() + p.x) * 3;
            uint side = (p.x + 3 * p.y + frame) % 4;
            float3 ray = side == 0 ? float3(0,0,1) : side == 1 ? float3(.6,0,.8) :
                         side == 2 ? float3(0,-.6,.8) : float3(-.6,0,.8);
            rays[i] = float4(ray, 2 + (p.x + frame) % 7);
            rays[i+1] = float4(float3(light.read(p).rgb), .5 + p.y % 6);
            rays[i+2] = float4(.25, .375, .5, ((p.y + frame) % 5) * .125);
        }
        """

    let frame: Int
    let fog: Bool

    var camera: SIMD3<Float> { [Float(frame % 5 - 2) / 2, -0.25, 0] }
    var base: SIMD4<Float> { [Float(frame % 128) / 32, 0.75, 1.5, 1] }

    /// Solve the four ray families analytically in Double. Do not read
    /// either the GPU map or its generated records to construct the oracle.
    func compare(_ buffer: any MTLBuffer) throws -> Double {
        var worst = 0.0
        let values = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let origin = Double(frame % 5 - 2) * 0.5
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let entry: Double, exit: Double
                switch (x + 3 * y + frame) & 3 {
                case 0: entry = 1; exit = 4
                case 1: entry = 1.25; exit = min(5, (1.5 - origin) / 0.6)
                case 2: entry = 1.25; exit = 0.75 / 0.6
                default: entry = 1.25; exit = min(5, (1.5 + origin) / 0.6)
                }
                let wall = Double(2 + (x + frame) % 7)
                let pane = Double(y % 6) + 0.5
                let opacity = pane < wall ? Double((frame + y) % 5) / 8 : 0
                func transmission(_ distance: Double) -> Double {
                    fog ? exp(-max(0, min(exit, distance) - entry) / 8) : 1
                }
                let wallColor = SIMD3<Double>(Double(frame % 128) / 32 + Double(x % 32) / 16,
                                              0.75 + Double(y % 16) / 16, 1.5 + Double((x + y) % 8) / 16)
                let haze = SIMD3<Double>(0.1875, 0.25, 0.375)
                let film = SIMD3<Double>(0.25, 0.375, 0.5)
                let opaque = (wallColor - haze) * (transmission(wall) * (1 - opacity))
                let expected = haze + opaque + (film - haze) * (transmission(pane) * opacity)
                let result = values[y * Self.width + x]
                guard result.w == 1 else { throw RenderError.badCommand("Volume alpha") }
                for c in 0..<3 {
                    let error = abs(Double(result[c]) - expected[c])
                    guard error <= 0.0001 else { throw RenderError.badCommand("Volume reference mismatch") }
                    worst = max(worst, error)
                }
            }
        }
        return worst
    }
}
